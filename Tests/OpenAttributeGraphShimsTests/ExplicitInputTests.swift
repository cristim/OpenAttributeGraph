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

private struct Pair {
    var first: Int
    var second: Int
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

    @Test
    func addedOffsetAndIndirectInputsMakeTheRuleStale() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let pair = Attribute(value: Pair(first: 1, second: 2))
            let source = Attribute(value: 1)
            let offsetRule = Attribute(CountingRule(log: Log()))
            offsetRule.addInput(pair[offset: { .of(&$0.second) }], token: 0)
            let indirectRule = Attribute(CountingRule(log: Log()))
            indirectRule.addInput(IndirectAttribute(source: source).identifier, token: 0)
            #expect(offsetRule.value == 1)
            #expect(indirectRule.value == 1)

            pair.value = Pair(first: 1, second: 3)
            source.value = 2
            #expect(offsetRule.value == 2)
            #expect(indirectRule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anAddedIndirectInputBringsItsDependency() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let dependency = Attribute(value: 1)
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            indirect.identifier.indirectDependency = dependency.identifier
            let rule = Attribute(CountingRule(log: Log()))
            rule.addInput(indirect.identifier, token: 0)
            #expect(rule.value == 1)

            dependency.value = 2
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }
}
