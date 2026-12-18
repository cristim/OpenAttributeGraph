//
//  RuleEvaluationTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var previousValues: [Int?] = []
}

private struct IncrementRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        log.previousValues.append(hasValue ? value : nil)
        value = source + 1
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct RuleEvaluationTests {
    @Test
    func changedInputKeepsPreviousRuleValue() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(IncrementRule(source: source, log: log))
            #expect(rule.value == 2)

            source.value = 10
            #expect(rule.value == 11)

            // A stateful rule can compare with, or keep, what it produced before its inputs changed.
            #expect(log.previousValues == [nil, 2])
        }
    }
}
