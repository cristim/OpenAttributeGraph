//
//  ChangedInputTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var changes: [[Bool]] = []
    var anyChanged: [Bool] = []
    var readsInput = true
    var runs = 0
}

private struct TwoReadsRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([$source.changedValue().changed, $source.changedValue().changed])
        value = source + other.value
    }
}

private struct NestedReadRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let inner: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        let first = $source.changedValue().changed
        _ = inner.value
        log.changes.append([first, $source.changedValue().changed])
        value = source
    }
}

private struct SignalRule: StatefulRule {
    typealias Value = Int

    let signal: Attribute<Void>
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([signal.changedValue().changed])
        value = other.value
    }
}

private struct AnyInputRule: StatefulRule {
    typealias Value = Int

    let included: Attribute<Int>
    let excluded: Attribute<Int>
    let trigger: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.anyChanged.append(Graph.anyInputsChanged(excluding: [excluded.identifier, trigger.identifier]))
        value = trigger.value + excluded.value + included.value
    }
}

/// Reads `input` only while `log.readsInput` is set.
private struct SometimesReadingRule: StatefulRule {
    typealias Value = Int

    let input: Attribute<Int>
    let trigger: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.anyChanged.append(Graph.anyInputsChanged(excluding: [trigger.identifier]))
        value = trigger.value + (log.readsInput ? input.value : 0)
    }
}

/// Asks for changes on every update, and reads `input` only while `log.readsInput` is set.
private struct ReturningRule: StatefulRule {
    typealias Value = Int

    let input: Attribute<Int>
    let trigger: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.anyChanged.append(Graph.anyInputsChanged(excluding: [trigger.identifier]))
        if log.readsInput { log.changes.append([input.changedValue().changed]) }
        value = trigger.value
    }
}

private struct SkippingRule: StatefulRule {
    typealias Value = Int

    let input: Attribute<Int>
    let trigger: Attribute<Int>

    mutating func updateValue() {
        _ = trigger.value
        if !hasValue || Graph.anyInputsChanged(excluding: [trigger.identifier]) {
            value = input.value
        }
    }
}

private struct MixedReadsRule: StatefulRule {
    typealias Value = Int

    let input: Attribute<Int>
    let trigger: Attribute<Int>
    let log: Log

    private var anyChanged: Bool { Graph.anyInputsChanged(excluding: [trigger.identifier]) }

    mutating func updateValue() {
        log.changes.append([anyChanged, input.changedValue().changed, anyChanged])
        value = trigger.value
    }
}

private struct MainThreadRule: StatefulRule {
    typealias Value = Int

    static var flags: Flags { .mainThread }

    let source: Attribute<Int>
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([source.changedValue().changed, source.changedValue().changed])
        value = other.value
    }
}

private struct CountingRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    var value: Int {
        log.runs += 1
        return source.value
    }
}

/// An external attribute that produces its own value.
private struct CountingBody: _AttributeBody {
    let log: Log

    static func _update(_ body: UnsafeMutableRawPointer, attribute _: AnyAttribute) {
        let log = body.assumingMemoryBound(to: CountingBody.self).pointee.log
        log.runs += 1
        withUnsafePointer(to: log.runs) { Graph.setOutputValue($0) }
    }
}

private struct DoubleRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

private final class Current {
    var input: Attribute<Int>

    init(_ input: Attribute<Int>) { self.input = input }
}

/// Reads whatever `current` holds, and leaves it out when it asks for changes.
private struct SwitchingRule: StatefulRule {
    typealias Value = Int

    let current: Current
    let trigger: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.anyChanged.append(Graph.anyInputsChanged(excluding: [current.input.identifier, trigger.identifier]))
        value = trigger.value + current.input.value
    }
}

/// Invalidates `doomed` when `source` becomes 2.
private struct InvalidatingRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>
    let doomed: Subgraph

    var value: Int {
        let value = source.value
        if value == 2 { doomed.invalidate() }
        return value
    }
}

private struct Pair {
    var first: Int
    var second: Int
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ChangedInputTests {
    private func withSubgraph(_ body: () -> Void) {
        withGraph { _, _ in body() }
    }

    private func withGraph(_ body: (Graph, Subgraph) -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply { body(graph, subgraph) }
    }

    @Test
    func everyReadInOneUpdateSaysTheSame() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let other = Attribute(value: 0)
            let rule = Attribute(TwoReadsRule(source: source, other: other, log: log))
            _ = rule.value
            source.value = 2
            _ = rule.value
            other.value = 1
            _ = rule.value
            #expect(log.changes == [[true, true], [true, true], [false, false]])
        }
    }

    @Test
    func anotherRuleRunInBetweenDoesNotChangeTheAnswer() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let inner = Attribute(DoubleRule(source: source))
            let rule = Attribute(NestedReadRule(source: source, inner: inner, log: log))
            _ = rule.value
            source.value = 2
            _ = rule.value
            #expect(log.changes == [[true, true], [true, true]])
        }
    }

    @Test
    func invalidatedSignalCountsAsChangedOnce() {
        withSubgraph {
            let log = Log()
            let signal = Attribute(value: ())
            let other = Attribute(value: 0)
            let rule = Attribute(SignalRule(signal: signal, other: other, log: log))
            _ = rule.value
            other.value = 1
            _ = rule.value
            signal.invalidateValue()
            _ = rule.value
            other.value = 2
            _ = rule.value
            #expect(log.changes == [[true], [false], [true], [false]])
        }
    }

    @Test
    func invalidatedExternalAttributeKeepsItsValue() {
        withSubgraph {
            let source = Attribute(value: 7)
            source.invalidateValue()
            #expect(source.identifier.hasValue)
            #expect(source.value == 7)
        }
    }

    @Test
    func anyInputsChangedLeavesOutTheExcludedOnes() {
        withSubgraph {
            let log = Log()
            let included = Attribute(value: 1)
            let excluded = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let rule = Attribute(AnyInputRule(included: included, excluded: excluded, trigger: trigger, log: log))
            _ = rule.value
            log.anyChanged = []
            trigger.value = 2
            _ = rule.value
            excluded.value = 2
            _ = rule.value
            included.value = 2
            #expect(rule.value == 6)
            trigger.value = 3
            _ = rule.value
            #expect(log.anyChanged == [false, false, true, false])
        }
    }

    @Test
    func anyInputsChangedSeesAChangeBehindAnotherRule() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let constant = Attribute(value: 0)
            let rule = Attribute(AnyInputRule(included: Attribute(DoubleRule(source: source)), excluded: constant,
                                              trigger: constant, log: log))
            _ = rule.value
            source.value = 2
            #expect(rule.value == 4)
            #expect(log.anyChanged.last == true)
        }
    }

    @Test
    func anyInputsChangedLeavesOutAnOffsetAttribute() {
        withSubgraph {
            let log = Log()
            let pair = Attribute(value: Pair(first: 1, second: 2))
            let included = Attribute(value: 0)
            let second = pair[offset: { .of(&$0.second) }]
            let rule = Attribute(AnyInputRule(included: included, excluded: second, trigger: second, log: log))
            _ = rule.value
            pair.value = Pair(first: 1, second: 5)
            #expect(rule.value == 10)
            #expect(log.anyChanged.last == false)
        }
    }

    @Test
    func anyInputsChangedSeesTheSiblingOfAnExcludedOffset() {
        withSubgraph {
            let log = Log()
            let pair = Attribute(value: Pair(first: 1, second: 2))
            let first = pair[offset: { .of(&$0.first) }]
            let second = pair[offset: { .of(&$0.second) }]
            let rule = Attribute(AnyInputRule(included: second, excluded: first, trigger: first, log: log))
            _ = rule.value
            pair.value = Pair(first: 1, second: 5)
            #expect(rule.value == 7)
            #expect(log.anyChanged.last == true)
        }
    }

    @Test
    func anyInputsChangedLeavesOutAnIndirectAttributeAndItsDependency() {
        withSubgraph {
            let log = Log()
            let constant = Attribute(value: 0)
            let dependencySource = Attribute(value: 0)
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            indirect.identifier.indirectDependency = Attribute(DoubleRule(source: dependencySource)).identifier
            let excluded = Attribute<Int>(identifier: indirect.identifier)
            let rule = Attribute(AnyInputRule(included: constant, excluded: excluded, trigger: excluded, log: log))
            _ = rule.value
            dependencySource.value = 1
            _ = rule.value
            #expect(log.anyChanged.count == 2)
            #expect(log.anyChanged.last == false)
        }
    }

    // What a preference transform does: it reads its inputs only when one of them changed.
    @Test
    func anyInputsChangedSeesAChangeAfterAnUpdateThatSkippedTheInput() {
        withSubgraph {
            let input = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let rule = Attribute(SkippingRule(input: input, trigger: trigger))
            #expect(rule.value == 1)
            for value in 2 ... 3 {
                trigger.value = value
                _ = rule.value
            }
            input.value = 5
            #expect(rule.value == 5)
        }
    }

    @Test
    func anyInputsChangedReportsAChangeOfAnAbandonedInputOnce() {
        withSubgraph {
            let log = Log()
            let input = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let rule = Attribute(SometimesReadingRule(input: input, trigger: trigger, log: log))
            _ = rule.value
            log.readsInput = false
            input.value = 2
            _ = rule.value
            trigger.value = 2
            _ = rule.value
            #expect(log.anyChanged.suffix(2) == [true, false])
        }
    }

    @Test
    func readingAnAbandonedInputAgainSaysItChanged() {
        withSubgraph {
            let log = Log()
            let input = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let rule = Attribute(ReturningRule(input: input, trigger: trigger, log: log))
            _ = rule.value
            log.readsInput = false
            trigger.value = 2
            _ = rule.value
            input.value = 2
            _ = rule.value
            #expect(log.anyChanged.last == true)
            log.readsInput = true
            trigger.value = 3
            _ = rule.value
            #expect(log.changes == [[true], [true]])
        }
    }

    @Test
    func anyInputsChangedAgreesWithReadsBeforeAndAfterIt() {
        withSubgraph {
            let log = Log()
            let input = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let rule = Attribute(MixedReadsRule(input: input, trigger: trigger, log: log))
            _ = rule.value
            input.value = 2
            _ = rule.value
            trigger.value = 2
            _ = rule.value
            #expect(log.changes.suffix(2) == [[true, true, true], [false, false, false]])
        }
    }

    @Test
    func anyInputsChangedDoesNotRunARuleOfAnInvalidatedSubgraph() {
        withGraph { graph, subgraph in
            let log = Log()
            let inputLog = Log()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            subgraph.addChild(child)
            var input = source
            child.apply { input = Attribute(CountingRule(source: source, log: inputLog)) }
            let rule = Attribute(SometimesReadingRule(input: input, trigger: trigger, log: log))
            _ = rule.value
            child.invalidate()
            log.readsInput = false
            source.value = 2
            trigger.value = 2
            _ = rule.value
            #expect(inputLog.runs == 1)
            #expect(log.anyChanged.last == false)
        }
    }

    @Test
    func anyInputsChangedSurvivesTheDestructionOfAnInput() {
        withGraph { graph, _ in
            let log = Log()
            let source = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let doomed = Subgraph(graph: graph)
            let input = doomed.apply { Attribute(value: 1) }
            let invalidating = Attribute(InvalidatingRule(source: source, doomed: doomed))
            let rule = Attribute(SometimesReadingRule(input: invalidating, trigger: trigger, log: log))
            rule.addInput(input, token: 0)
            _ = rule.value
            // Bringing the first input up to date invalidates the subgraph of the second one.
            source.value = 2
            _ = rule.value
            // By now the second input is destroyed. It neither counts as changed nor keeps the rule from running.
            trigger.value = 2
            #expect(rule.value == 4)
            #expect(log.anyChanged.suffix(2) == [true, false])
        }
    }

    @Test
    func anyInputsChangedForgetsWhatWasReadThroughADestroyedOffset() {
        withGraph { graph, _ in
            let log = Log()
            let source = Attribute(value: Pair(first: 1, second: 1))
            let trigger = Attribute(value: 1)
            let children = [Subgraph(graph: graph), Subgraph(graph: graph)]
            let offsets = children.map { $0.apply { source.unsafeOffset(at: 0, as: Int.self) } }
            let current = Current(offsets[0])
            let rule = Attribute(SwitchingRule(current: current, trigger: trigger, log: log))
            #expect(rule.value == 2)
            children[0].invalidate()
            current.input = offsets[1]
            trigger.value = 2
            #expect(rule.value == 3)
            source.value = Pair(first: 5, second: 1)
            #expect(rule.value == 7)
            #expect(log.anyChanged.last == false)
        }
    }

    @Test
    func anyInputsChangedSeesAnAddedSignalOnce() {
        withSubgraph {
            let log = Log()
            let signal = Attribute(type: Void.self)
            let trigger = Attribute(value: 1)
            let rule = Attribute(SometimesReadingRule(input: Attribute(value: 1), trigger: trigger, log: log))
            rule.addInput(signal, token: 0)
            _ = rule.value
            signal.invalidateValue()
            _ = rule.value
            trigger.value = 2
            _ = rule.value
            #expect(log.anyChanged.suffix(2) == [true, false])
        }
    }

    @Test
    func readsOnAnotherThreadCountForTheSameUpdate() {
        withGraph { graph, _ in
            let log = Log()
            let source = Attribute(value: 1)
            let other = Attribute(value: 1)
            let rule = Attribute(MainThreadRule(source: source, other: other, log: log))
            func update() {
                graph.withMainThreadHandler(runOnAnotherThread) { _ = rule.value }
            }
            update()
            other.value = 2
            update()
            source.value = 2
            update()
            #expect(log.changes == [[true, true], [false, false], [true, true]])
        }
    }

    @Test
    func invalidatedExternalAttributeRunsItsBodyAgain() {
        withSubgraph {
            let log = Log()
            let attribute: Attribute<Int> = withUnsafePointer(to: CountingBody(log: log)) { body in
                Attribute(body: body, value: nil, flags: .external) { CountingBody._update }
            }
            #expect(attribute.value == 1)
            attribute.invalidateValue()
            #expect(attribute.value == 2)
        }
    }

    @Test
    func mutatingAnExternalBodyKeepsTheValueAndCountsAsChanged() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 7)
            let rule = Attribute(TwoReadsRule(source: source, other: Attribute(value: 0), log: log))
            _ = rule.value
            source.mutateBody(as: External<Int>.self, invalidating: true) { _ in }
            #expect(rule.value == 7)
            #expect(log.changes.last == [true, true])
        }
    }
}
