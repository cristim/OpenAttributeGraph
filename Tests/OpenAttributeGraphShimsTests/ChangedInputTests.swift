//
//  ChangedInputTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var changes: [[Bool]] = []
    var anyChanged: [Bool] = []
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
        value = included.value + excluded.value + trigger.value
    }
}

private struct DoubleRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

private struct Pair {
    var first: Int
    var second: Int
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ChangedInputTests {
    private func withSubgraph(_ body: () -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply(body)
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
    func anyInputsChangedExcludesTheSourceOfAnOffsetAttribute() {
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
}
