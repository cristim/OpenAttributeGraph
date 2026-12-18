//
//  ExplicitInputTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var evaluations = 0
}

private struct CountingRule: StatefulRule {
    typealias Value = Int

    let log: Log

    mutating func updateValue() {
        log.evaluations += 1
        value = log.evaluations
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ExplicitInputTests {
    @Test
    func invalidatedExplicitInputMakesRuleStale() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let log = Log()
            let signal = Attribute(value: ())
            let rule = Attribute(CountingRule(log: log))
            rule.addInput(signal, token: 0)
            #expect(rule.value == 1)
            #expect(rule.value == 1)

            // The rule never reads the signal, but it declared the signal as an input.
            signal.invalidateValue()
            #expect(rule.value == 2)
            #expect(log.evaluations == 2)
        }
    }
}
