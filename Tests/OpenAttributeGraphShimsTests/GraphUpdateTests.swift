//
//  GraphUpdateTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
}

private struct Pair {
    var first: Int
    var second: Int
}

private struct PairRule: Rule {
    typealias Value = Pair

    let log: Log

    var value: Pair {
        log.runs += 1
        return Pair(first: 1, second: log.runs)
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphUpdateTests {
    private func withGraph(_ body: (Graph) -> Void) {
        let graph = Graph()
        Subgraph(graph: graph).apply { body(graph) }
        withExtendedLifetime(graph) {}
    }

    @Test
    func invalidatingAnOffsetOrIndirectAttributeRunsItsSourceAgain() {
        withGraph { _ in
            let log = Log()
            let rule = Attribute(PairRule(log: log))
            let second = rule[offset: { .of(&$0.second) }]
            let indirect = IndirectAttribute(source: rule)
            #expect(second.value == 1)
            second.invalidateValue()
            #expect(second.value == 2)
            indirect.identifier.invalidateValue()
            #expect(second.value == 3)
        }
    }

    @Test
    func updatingAndPrefetchingRunAStaleRuleWithoutReadingIt() {
        withGraph { _ in
            let log = Log()
            let rule = Attribute(PairRule(log: log))
            rule.updateValue()
            #expect(log.runs == 1)
            #expect(rule.hasValue)
            rule.updateValue()
            #expect(log.runs == 1)
            rule.invalidateValue()
            IndirectAttribute(source: rule).identifier.prefetchValue()
            #expect(log.runs == 2)
        }
    }

    @Test
    func validatingTheRightTypeSucceeds() {
        withGraph { _ in
            let source = Attribute(value: 1)
            source.validate()
            IndirectAttribute(source: source).projectedValue.validate()
        }
    }

    @Test
    func readsInsideAnUpdateOfARuleAreItsInputs() {
        withGraph { _ in
            let source = Attribute(value: 1)
            let rule = Attribute(PairRule(log: Log()))
            _ = rule.value
            var current: AnyAttribute?
            AnyRuleContext(attribute: rule.identifier).update {
                _ = source.value
                current = AnyAttribute.current
            }
            #expect(current == rule.identifier)
            #expect(AnyAttribute.current == nil)
            source.value = 2
            #expect(rule.valueState.contains(.dirty))
        }
    }

    @Test
    func invalidatingAllValuesRunsTheRulesOfThatGraphAgain() {
        let other = Graph()
        let otherLog = Log()
        let kept = Subgraph(graph: other).apply { Attribute(PairRule(log: otherLog)) }
        _ = kept.value
        withGraph { graph in
            let log = Log()
            let source = Attribute(value: 7)
            let rule = Attribute(PairRule(log: log))
            _ = rule.value
            graph.invalidateAllValues()
            #expect(!rule.hasValue)
            #expect(source.value == 7)
            #expect(rule.value.second == 2)
            #expect(kept.hasValue)
        }
        withExtendedLifetime(other) {}
    }
}
