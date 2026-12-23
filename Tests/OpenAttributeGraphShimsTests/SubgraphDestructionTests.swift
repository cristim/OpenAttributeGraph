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
}
