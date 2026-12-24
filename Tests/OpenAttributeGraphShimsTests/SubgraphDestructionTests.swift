//
//  SubgraphDestructionTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private let flagged = AnyAttribute.Flags(rawValue: 1 << 0)

private final class Token {
    let number: Int
    let onDeinit: () -> Void

    init(_ number: Int = 0, onDeinit: @escaping () -> Void = {}) {
        self.number = number
        self.onDeinit = onDeinit
    }

    deinit { onDeinit() }
}

private final class Log {
    var destroys = 0
    weak var body: Token?
    weak var value: Token?
}

// A rule whose body and value each hold an object, with hooks to run while it is evaluated or destroyed.
private struct Probe: StatefulRule, ObservedAttribute {
    typealias Value = Token

    let log: Log
    let held = Token()
    var onUpdate: () -> Void = {}
    var onDestroy: () -> Void = {}
    var onValueDeinit: () -> Void = {}

    mutating func updateValue() {
        onUpdate()
        let token = Token(42, onDeinit: onValueDeinit)
        log.value = token
        value = token
    }

    mutating func destroy() {
        log.destroys += 1
        onDestroy()
    }
}

private struct UnflaggedProbe: StatefulRule {
    typealias Value = Int

    static var _hasDestroySelf: Bool { false }
    static func _destroySelf(_: UnsafeMutableRawPointer) {
        Issue.record("_destroySelf called for a type without one")
    }

    mutating func updateValue() { value = 0 }
}

private struct Reading: Rule {
    typealias Value = Int

    let body: () -> Int

    var value: Int { body() }
}

#if OPENATTRIBUTEGRAPH_TEST_HOOKS
@_silgen_name("OAGAttributeObserverCountForTesting")
private func observerCount(_ attribute: AnyAttribute) -> UInt32
#endif

private struct Pair {
    var first: Int
    var second: Token
}

// Creates and evaluates a probe without keeping a reference to its objects.
private func makeProbe(in subgraph: Subgraph, _ probe: Probe) -> Attribute<Token> {
    subgraph.apply {
        let attribute = Attribute(probe)
        probe.log.body = probe.held
        _ = attribute.value.number
        return attribute
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphDestructionTests {
    let graph = Graph()

    private func makeSubgraph() -> Subgraph { Subgraph(graph: graph) }

    @Test
    func invalidateDestroysOnceAndFreesBodyAndValue() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        _ = subgraph.apply { Attribute(UnflaggedProbe()).value }
        #expect(log.body != nil && log.value != nil)

        subgraph.invalidate()
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value == nil)
        #expect(!attribute.hasValue)
        subgraph.invalidate()
        #expect(log.destroys == 1)
    }

    @Test
    func invalidatingAParentDestroysTheChild() {
        let parent = makeSubgraph()
        let child = makeSubgraph()
        parent.addChild(child)
        let log = Log()
        _ = makeProbe(in: child, Probe(log: log))

        parent.invalidate()
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value == nil)
    }

    @Test
    func releasingASubgraphDestroysItsAttributes() {
        let log = Log()
        do {
            let subgraph = makeSubgraph()
            _ = makeProbe(in: subgraph, Probe(log: log))
            #expect(log.destroys == 0)
        }
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value == nil)
    }

    @Test
    func aRuleThatInvalidatesItsSubgraphFinishesBeforeItIsDestroyed() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let source = doomed.apply { Attribute(value: 5) }
        let rule = doomed.apply {
            Attribute(Reading {
                doomed.invalidate()
                return source.value
            })
        }
        _ = makeProbe(in: doomed, Probe(log: log))
        let outer = live.apply {
            Attribute(Reading {
                let value = rule.value
                #expect(log.destroys == 0)
                return value
            })
        }
        #expect(outer.value == 5)
        #expect(log.destroys == 1)
        #expect(AnyWeakAttribute(rule.identifier).attribute == nil)
    }

    // The value is still being handed to the caller, so the next evaluation destroys.
    @Test
    func aDirectReadOfASelfInvalidatingRuleReturnsItsValue() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let probe = doomed.apply { Attribute(Probe(log: log, onUpdate: { doomed.invalidate() })) }
        #expect(probe.value.number == 42)
        #expect(log.destroys == 0)

        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(log.value == nil)
    }

    @Test
    func invalidationInsideForEachIsDeferred() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        attribute.flags = flagged
        var visited = 0
        subgraph.forEach(flagged) { _ in
            visited += 1
            subgraph.invalidate()
            #expect(log.destroys == 0)
        }
        #expect(visited == 1)
        #expect(log.destroys == 1)
    }

    @Test
    func invalidationInsideMutateBodyIsDeferred() {
        let subgraph = makeSubgraph()
        let log = Log()
        let attribute = makeProbe(in: subgraph, Probe(log: log))
        attribute.mutateBody(as: Probe.self, invalidating: true) { body in
            subgraph.invalidate()
            #expect(log.destroys == 0)
            #expect(body.held.number == 0)
        }
        #expect(log.destroys == 1)
    }

    @Test
    func updateDestroysAfterAllItsRulesRan() {
        let doomed = makeSubgraph()
        let updated = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        var destroysSeen: [Int] = []
        updated.apply {
            let invalidating = Attribute(Reading { doomed.invalidate(); return 0 })
            invalidating.flags = flagged
            let observing = Attribute(Reading { destroysSeen.append(log.destroys); return 0 })
            observing.flags = flagged
        }
        updated.update(flags: flagged)
        #expect(destroysSeen == [0])
        #expect(log.destroys == 1)
    }

    @Test
    func destroyCanReadAttributesOfItsSubgraph() {
        let subgraph = makeSubgraph()
        var read: [Int] = []
        let older = subgraph.apply { Attribute(value: 9) }
        var newer: Attribute<Token>?
        _ = makeProbe(in: subgraph, Probe(log: Log(), onDestroy: { read.append(older.value + newer!.value.number) }))
        newer = makeProbe(in: subgraph, Probe(log: Log()))
        subgraph.invalidate()
        #expect(read == [51])
    }

    @Test
    func destroyAndDeinitMayInvalidateOtherSubgraphs() {
        let first = makeSubgraph()
        let second = makeSubgraph()
        let third = makeSubgraph()
        let logs = [Log(), Log(), Log()]
        var bodyAliveAfterInvalidating = false
        _ = makeProbe(in: first, Probe(log: logs[0], onDestroy: {
            second.invalidate()
            bodyAliveAfterInvalidating = logs[0].body != nil
        }))
        _ = makeProbe(in: second, Probe(log: logs[1], onValueDeinit: { third.invalidate() }))
        _ = makeProbe(in: third, Probe(log: logs[2]))

        first.invalidate()
        #expect(bodyAliveAfterInvalidating)
        #expect(logs.map(\.destroys) == [1, 1, 1])
        #expect(logs.allSatisfy { $0.body == nil && $0.value == nil })
    }

    @Test
    func aSurvivingInputCanBeSetAfterItsReaderIsDestroyed() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let source = live.apply { Attribute(value: 1) }
        let reader = doomed.apply { Attribute(Reading { source.value }) }
        #expect(reader.value == 1)
        doomed.invalidate()
        source.value = 2
        #expect(source.value == 2)
    }

    @Test
    func weakAttributesAreNilAfterDestruction() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let kept = live.apply { Attribute(value: 1) }
        let gone = doomed.apply { Attribute(value: 2) }
        let weakKept = WeakAttribute(kept)
        let weakGone = WeakAttribute(gone)
        #expect(weakGone.wrappedValue == 2)

        doomed.invalidate()
        #expect(weakGone.attribute == nil)
        #expect(weakGone.wrappedValue == nil)
        #expect(weakKept.attribute == kept)
        #expect(weakKept.wrappedValue == 1)
        #expect(WeakAttribute<Int>().attribute == nil)
    }

    @Test
    func offsetAttributesGoWithTheSubgraphTheyWereCreatedIn() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        #expect(part.value == 3)

        doomed.invalidate()
        #expect(AnyWeakAttribute(part.identifier).attribute == nil)
        #expect(whole.value.first == 3)
    }

    @Test
    func anIndirectAttributeFallsBackWhenItsSourceIsDestroyed() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let indirect = live.apply { IndirectAttribute(source: Attribute(value: 7)) }
        indirect.source = doomed.apply { Attribute(value: 41) }
        #expect(indirect.value == 41)

        doomed.invalidate()
        #expect(indirect.value == 7)
    }

    // The dependency's rule runs inside the read; what it invalidates must outlast the read.
    @Test(arguments: [true, false])
    func aDependencyThatInvalidatesWhatIsBeingRead(invalidatesSource: Bool) {
        let live = makeSubgraph()
        let sourceSubgraph = makeSubgraph()
        let indirectSubgraph = makeSubgraph()
        let log = Log()
        let source = makeProbe(in: sourceSubgraph, Probe(log: log))
        let indirect = indirectSubgraph.apply { IndirectAttribute(source: source) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                (invalidatesSource ? sourceSubgraph : indirectSubgraph).invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value.number == 42)
        #expect(log.destroys == 0)
    }

    @Test
    func aDeinitializerRunningDuringAnAssignmentIsDeferred() {
        let subgraph = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: subgraph, Probe(log: log))
        var destroysDuringAssignment = -1
        let whole = subgraph.apply {
            Attribute(value: Pair(first: 0, second: Token(onDeinit: {
                subgraph.invalidate()
                destroysDuringAssignment = log.destroys
            })))
        }
        let part = subgraph.apply { whole.unsafeOffset(at: MemoryLayout<Pair>.offset(of: \.second)!, as: Token.self) }
        #expect(part.setValue(Token(8)))
        #expect(destroysDuringAssignment == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func theInvalidationCallbackStillFindsTheAttribute() {
        let subgraph = makeSubgraph()
        let attribute = subgraph.apply {
            Attribute(value: Token(onDeinit: { subgraph.invalidate() }))
        }
        var found: [Bool] = []
        graph.onInvalidation { found.append(AnyWeakAttribute($0).attribute != nil) }
        attribute.invalidateValue()
        #expect(found == [true])
        #expect(AnyWeakAttribute(attribute.identifier).attribute == nil)
    }

    // A rule on another thread keeps everything alive until it ends.
    @Test
    func anEvaluationStartedDuringDestructionDefersTheRest() throws {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let blocker = live.apply {
            Attribute(Reading {
                started.signal()
                release.wait()
                return 0
            })
        }
        _ = makeProbe(in: doomed, Probe(log: log, onDestroy: {
            Thread {
                _ = blocker.value
                finished.signal()
            }.start()
            started.wait()
        }))
        doomed.invalidate()
        // Without it no thread was started and the wait below would never return.
        try #require(log.destroys == 1)
        #expect(log.value != nil)

        release.signal()
        finished.wait()
        #expect(log.value == nil)
        #expect(log.destroys == 1)
    }

    @Test
    func attributesCreatedForAnInvalidatedSubgraphAreDestroyed() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        doomed.invalidate()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        let part = doomed.apply { whole.unsafeOffset(at: 0, as: Int.self) }

        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(log.body == nil && log.value == nil)
        #expect(AnyWeakAttribute(part.identifier).attribute == nil)
        // Still alive here, so it was not its release that destroyed them.
        #expect(!doomed.isValid)
    }

    @Test
    func anAttributeCreatedByARuleAfterItInvalidatedItsSubgraphIsDestroyed() {
        let doomed = makeSubgraph()
        let live = makeSubgraph()
        let log = Log()
        let rule = doomed.apply {
            Attribute(Reading {
                doomed.invalidate()
                _ = makeProbe(in: doomed, Probe(log: log))
                return 1
            })
        }
        #expect(rule.value == 1)
        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(log.destroys == 1)
        #expect(!doomed.isValid)
    }

    @Test
    func aReleasedSubgraphIsForgottenByWhatWaitsToBeDestroyed() {
        let live = makeSubgraph()
        let graph = graph
        var forgotten = false
        let rule = live.apply {
            Attribute(Reading {
                var attribute: Attribute<Int>
                do {
                    let released = Subgraph(graph: graph)
                    attribute = released.apply { Attribute(value: 1) }
                }
                forgotten = attribute.identifier.subgraph2 == nil
                return 0
            })
        }
        #expect(rule.value == 0)
        #expect(forgotten)
    }

    @Test
    func anOffsetMadeByARuleThatReleasedItsSubgraphIsDestroyed() {
        let live = makeSubgraph()
        var owner: Subgraph? = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var part: Attribute<Int>?
        let rule = owner!.apply {
            Attribute(Reading {
                owner = nil
                part = whole.unsafeOffset(at: 0, as: Int.self)
                return 0
            })
        }
        #expect(rule.value == 0)
        #expect(live.apply { Attribute(Reading { 1 }).value } == 1)
        #expect(AnyWeakAttribute(part!.identifier).attribute == nil)
    }

    // destroy() of what the read's own destruction round destroys invalidates what is being read.
    @Test
    func aCascadeKeepsTheValueBeingReturned() {
        let read = makeSubgraph()
        let other = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { read.invalidate() }))
        let attribute = read.apply { Attribute(Probe(log: log, onUpdate: { other.invalidate() })) }
        #expect(attribute.value.number == 42)
        #expect(log.destroys == 0 && log.value != nil)
    }

    @Test
    func aCascadeKeepsTheValueReadThroughAnIndirectAttribute() {
        let live = makeSubgraph()
        let read = makeSubgraph()
        let other = makeSubgraph()
        let log = Log()
        let source = makeProbe(in: read, Probe(log: log))
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { read.invalidate() }))
        let indirect = live.apply { IndirectAttribute(source: source) }
        indirect.dependency = live.apply {
            Attribute(Reading {
                other.invalidate()
                return 0
            }).identifier
        }
        #expect(indirect.value.number == 42)
        #expect(log.destroys == 0 && log.value != nil)
    }

    @Test
    func aDestroyedRuleIsNotEvaluatedAgain() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let source = live.apply { Attribute(value: 1) }
        let unread = doomed.apply { Attribute(Reading { 7 }) }
        var newer: Attribute<Token>?
        var stale: Attribute<Int>?
        var seen: [Int?] = []
        _ = makeProbe(in: doomed, Probe(log: Log(), onDestroy: {
            // `unread` is destroyed after this, the two others were destroyed before it.
            seen = [unread.value, stale!.value, WeakAttribute(newer!).wrappedValue?.number]
        }))
        var updates = 0
        newer = makeProbe(in: doomed, Probe(log: Log(), onUpdate: { updates += 1 }))
        stale = doomed.apply { Attribute(Reading { source.value }) }
        #expect(stale!.value == 1)
        source.value = 2
        newer!.invalidateValue()

        doomed.invalidate()
        #expect(seen == [7, 1, nil])
        #expect(updates == 1)
    }

    @Test
    func anOffsetMadeByARuleLivesAsLongAsTheRule() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        var part: Attribute<Int>?
        let rule = live.apply {
            Attribute(Reading {
                part = part ?? whole.unsafeOffset(at: 0, as: Int.self)
                return part!.value
            })
        }
        #expect(reader.apply { rule.value } == 3)
        reader.invalidate()
        rule.invalidateValue()
        #expect(rule.value == 3)
    }

    @Test
    func aWeakOffsetOfADestroyedSourceIsNil() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let whole = doomed.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let part = live.apply { whole.unsafeOffset(at: 0, as: Int.self) }
        let weakPart = WeakAttribute(part)
        #expect(weakPart.wrappedValue == 1)

        doomed.invalidate()
        #expect(weakPart.attribute == nil)
        #expect(weakPart.wrappedValue == nil)
        #expect(!part.setValue(2))
    }

    @Test
    func destructionRunsThroughTheMainThreadHandlerOfItsGraph() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let input = live.apply { Attribute(value: 1) }
        let caller = pthread_self()
        var onCaller: [Bool] = []
        let record = { onCaller.append(pthread_equal(pthread_self(), caller) != 0) }
        _ = makeProbe(in: doomed, Probe(
            log: Log(),
            onDestroy: {
                _ = input.value
                record()
            },
            onValueDeinit: record
        ))
        let rule = live.apply { Attribute(Reading { doomed.invalidate(); return 1 }) }
        var handled = 0
        graph.withMainThreadHandler({ run in
            handled += 1
            // Needs the attribute lock, so it must not be held here.
            _ = input.value
            runOnAnotherThread(run)
        }) {
            _ = rule.value
        }
        #expect(onCaller == [false, false])
        // Once for the rule and once for the destruction.
        #expect(handled == 2)

        let other = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: other, Probe(log: log))
        Graph().withMainThreadHandler({ run in
            handled += 1
            run()
        }) {
            other.invalidate()
        }
        #expect(log.destroys == 1)
        #expect(handled == 2)

        // A callback inside destroy() ends a use of its own, which must not enter the handler again.
        let last = makeSubgraph()
        _ = makeProbe(in: last, Probe(log: log, onDestroy: { live.forEach(flagged) { _ in } }))
        graph.withMainThreadHandler({ run in
            handled += 1
            run()
        }) {
            last.invalidate()
        }
        #expect(log.destroys == 2)
        #expect(handled == 3)
    }

    @Test
    func theUpdateBlockIsReleasedWithTheAttribute() {
        let subgraph = makeSubgraph()
        weak var held: Token?
        var values: [Int] = []
        do {
            let token = Token(3)
            held = token
            let reading = Reading { token.number }
            let attribute = subgraph.apply {
                withUnsafePointer(to: reading) { body in
                    Attribute<Int>(body: body, value: nil) {
                        _ = token.number
                        return Reading._update
                    }
                }
            }
            values.append(attribute.value)
        }
        #expect(values == [3])
        #expect(held != nil)

        subgraph.invalidate()
        #expect(held == nil)
    }

    #if os(Linux) || os(macOS)
    @Test
    func aStrongReadOfADestroyedAttributeAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            // A subgraph does not keep its graph alive.
            let graph = Graph()
            withExtendedLifetime(graph) {
                let live = Subgraph(graph: graph)
                let doomed = Subgraph(graph: graph)
                let gone = doomed.apply { Attribute(value: 5) }
                let reader = live.apply { Attribute(Reading { gone.value }) }
                _ = reader.value
                doomed.invalidate()
                reader.invalidateValue()
                _ = reader.value
            }
        }
    }
    #endif

    #if OPENATTRIBUTEGRAPH_TEST_HOOKS
    @Test
    func aDestroyedReaderStopsObservingItsInput() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let source = live.apply { Attribute(value: 1) }
        let reader = doomed.apply { Attribute(Reading { source.value }) }
        #expect(reader.value == 1)
        #expect(observerCount(source.identifier) == 1)
        doomed.invalidate()
        #expect(observerCount(source.identifier) == 0)
    }
    #else
    @Test(.disabled("needs OPENATTRIBUTEGRAPH_TEST_HOOKS=1"))
    func aDestroyedReaderStopsObservingItsInput() {}
    #endif

    // What containers do: a rule makes a child subgraph and builds in it.
    @Test
    func whatARuleBuildsInAnAppliedSubgraphGoesWithIt() {
        let live = makeSubgraph()
        let child = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var made: [AnyWeakAttribute] = []
        let container = live.apply {
            Attribute(Reading {
                child.apply {
                    made.append(AnyWeakAttribute(whole.unsafeOffset(at: 0, as: Int.self).identifier))
                    made.append(AnyWeakAttribute(IndirectAttribute(source: whole).identifier))
                    made.append(AnyWeakAttribute(Attribute(value: 2).identifier))
                }
                return 0
            })
        }
        #expect(container.value == 0)
        #expect(made.map { $0.attribute != nil } == [true, true, true])

        child.invalidate()
        #expect(made.map { $0.attribute != nil } == [false, false, false])
    }

    @Test
    func whatADoomedRuleBuildsInALiveSubgraphSurvivesIt() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var made: [AnyWeakAttribute] = []
        let rule = doomed.apply {
            Attribute(Reading {
                live.apply {
                    made.append(AnyWeakAttribute(whole.unsafeOffset(at: 0, as: Int.self).identifier))
                    made.append(AnyWeakAttribute(IndirectAttribute(source: whole).identifier))
                    made.append(AnyWeakAttribute(Attribute(value: 2).identifier))
                }
                return 0
            })
        }
        #expect(rule.value == 0)

        doomed.invalidate()
        #expect(made.map { $0.attribute != nil } == [true, true, true])
    }

    // A shared frame of a matched geometry effect: the first view makes it, in the scope's subgraph, for all of them.
    @Test(arguments: [true, false])
    func whatARuleBuildsInTheAppliedCurrentSubgraphSurvivesTheRule(nested: Bool) {
        let scope = makeSubgraph()
        let other = makeSubgraph()
        let child = makeSubgraph()
        var frame: Attribute<Int>?
        let rule = child.apply {
            Attribute(Reading {
                if nested {
                    other.apply { scope.apply { frame = Attribute(value: 3) } }
                } else {
                    scope.apply { frame = Attribute(value: 3) }
                }
                return 0
            })
        }
        #expect(scope.apply { rule.value } == 0)

        child.invalidate()
        #expect(frame!.value == 3)
        scope.invalidate()
        #expect(AnyWeakAttribute(frame!.identifier).attribute == nil)
    }

    @Test
    func anApplyLeavesTheRuleTheOwnerOfWhatFollows() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        var cached: Attribute<Int>?
        let rule = doomed.apply {
            Attribute(Reading {
                live.apply {}
                cached = Attribute(value: 3)
                return 0
            })
        }
        #expect(live.apply { rule.value } == 0)

        doomed.invalidate()
        #expect(AnyWeakAttribute(cached!.identifier).attribute == nil)
    }

    @Test
    func aSurvivorOfADeallocatedSubgraphReportsItsOwner() {
        let owner = makeSubgraph()
        var cached: Attribute<Int>?
        do {
            let reader = makeSubgraph()
            let rule = owner.apply {
                Attribute(Reading {
                    cached = Attribute(value: 3)
                    return 0
                })
            }
            #expect(reader.apply { rule.value } == 0)
            #expect(cached!.subgraph === reader)
        }
        #expect(cached!.value == 3)
        #expect(cached!.subgraph === owner)
    }

    @Test
    func whatARuleCachesLivesAsLongAsTheRule() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        let other = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 3, second: Token())) }
        let constant = other.apply { Attribute(Reading { 1 }) }
        var value: Attribute<Int>?
        var inner: Attribute<Int>?
        var part: Attribute<Int>?
        let rule = live.apply {
            Attribute(Reading {
                // A nested evaluation inside an apply must leave this one as it was.
                _ = other.apply { constant.value }
                value = Attribute(value: 4)
                inner = Attribute(Reading {
                    part = whole.unsafeOffset(at: 0, as: Int.self)
                    return 5
                })
                return 0
            })
        }
        #expect(reader.apply { rule.value } == 0)
        #expect(reader.apply { inner!.value } == 5)

        reader.invalidate()
        #expect(value!.value == 4)
        #expect(inner!.value == 5)
        #expect(part!.value == 3)
    }

    @Test(arguments: [true, false])
    func ownershipFollowsTheRuleRunThroughAHandler(onAnotherThread: Bool) {
        let live = makeSubgraph()
        let other = makeSubgraph()
        let child = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        var cached: Attribute<Int>?
        var built: AnyWeakAttribute?
        let rule = live.apply {
            Attribute(Reading {
                cached = whole.unsafeOffset(at: 0, as: Int.self)
                built = child.apply { AnyWeakAttribute(Attribute(value: 2).identifier) }
                return 0
            })
        }
        graph.withMainThreadHandler({ run in
            guard onAnotherThread else {
                // The handler's own apply is not one of the rule.
                other.apply { run() }
                return
            }
            runOnAnotherThread(run)
        }) {
            #expect(rule.value == 0)
        }
        other.invalidate()
        child.invalidate()
        #expect(cached!.value == 1)
        #expect(built!.attribute == nil)
    }

    // A handler may hop to a thread that is partway through another rule, which has to keep its owner afterwards.
    @Test
    func aRuleThatRunsAnotherRulesBodyKeepsItsOwner() {
        let live = makeSubgraph()
        let reader = makeSubgraph()
        let whole = live.apply { Attribute(value: Pair(first: 1, second: Token())) }
        let handled = live.apply { Attribute(Reading { 2 }) }
        let posted = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var job: (() -> Void)?
        var part: Attribute<Int>?
        let host = live.apply {
            Attribute(Reading {
                posted.wait()
                job!()
                job = nil
                done.signal()
                part = whole.unsafeOffset(at: 0, as: Int.self)
                return 0
            })
        }
        Thread {
            _ = reader.apply { host.value }
            finished.signal()
        }.start()
        graph.withMainThreadHandler({ run in
            withoutActuallyEscaping(run) { run in
                job = run
                posted.signal()
                done.wait()
            }
        }) {
            #expect(handled.value == 2)
        }
        finished.wait()
        reader.invalidate()
        #expect(AnyWeakAttribute(part!.identifier).attribute != nil)
    }

    @Test
    func aHandlerThatUsesTheGraphFirstIsEnteredOnce() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        var entered = 0
        var destroysBeforeTheBody: Int?
        graph.withMainThreadHandler({ run in
            entered += 1
            // Ends a use of its own. Bounded, so that a failure does not overflow the stack.
            if entered == 1 {
                live.forEach(flagged) { _ in }
                destroysBeforeTheBody = log.destroys
            }
            run()
        }) {
            doomed.invalidate()
        }
        #expect(entered == 1)
        #expect(destroysBeforeTheBody == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func aHandlerThatDoesNotRunTheBodyLeavesTheRestToALaterUse() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        graph.withMainThreadHandler({ _ in }) {
            doomed.invalidate()
        }
        #expect(log.destroys == 0)
        live.forEach(flagged) { _ in }
        #expect(log.destroys == 1)
    }

    @Test
    func anInPlaceDestructionDoesNotEnterTheHandler() {
        let otherGraph = Graph()
        let doomed = makeSubgraph()
        let other = Subgraph(graph: otherGraph)
        let log = Log()
        _ = makeProbe(in: doomed, Probe(log: log))
        _ = makeProbe(in: other, Probe(log: Log(), onDestroy: { doomed.invalidate() }))
        var entered = 0
        withExtendedLifetime(otherGraph) {
            graph.withMainThreadHandler({ run in
                entered += 1
                run()
            }) {
                other.invalidate()
            }
        }
        #expect(entered == 0)
        #expect(log.destroys == 1)
    }

    @Test
    func aDestroyedDependencyIsSkipped() {
        let live = makeSubgraph()
        let doomed = makeSubgraph()
        let indirect = live.apply { IndirectAttribute(source: Attribute(value: 7)) }
        indirect.dependency = doomed.apply { Attribute(value: 0).identifier }
        doomed.invalidate()
        #expect(indirect.value == 7)
    }

    #if os(Linux) || os(macOS)
    @Test
    func aStrongReadOfARuleDestroyedWithoutAValueAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            withExtendedLifetime(graph) {
                let doomed = Subgraph(graph: graph)
                var newer: Attribute<Int>?
                // The value has to be used, or nothing loads it.
                _ = makeProbe(in: doomed, Probe(log: Log(), onDestroy: { fputs("\(newer!.value)", stderr) }))
                newer = doomed.apply { Attribute(Reading { 1 }) }
                doomed.invalidate()
            }
        }
    }
    #endif
}
