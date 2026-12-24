//
//  GraphUpdateTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private typealias CounterQueryType = Graph.CounterQueryType

private final class Log {
    var runs = 0
    var counters: [UInt64] = []
}

private struct IncrementRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>

    var value: Int { source.value + 1 }
}

private struct UpdatingRule: Rule {
    typealias Value = Int

    let graph: Graph
    let other: Graph
    let log: Log

    var value: Int {
        log.counters = [
            graph.counter(for: .threadUpdating),
            graph.counter(for: .contextThreadUpdating),
            other.counter(for: .contextThreadUpdating),
            Graph.withoutUpdate { graph.counter(for: .threadUpdating) },
        ]
        return 0
    }
}

private struct BackgroundRule: Rule {
    typealias Value = Int

    static var flags: Flags { [] }

    let source: Attribute<Int>

    var value: Int { source.value + 1 }
}

private struct InvalidatingRule: StatefulRule {
    typealias Value = Int

    let graph: Graph
    let log: Log

    mutating func updateValue() {
        value = 1
        graph.invalidateAllValues()
        log.runs = hasValue ? 1 : 0
    }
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
        withGraph { graph in
            let source = Attribute(value: 1)
            let rule = Attribute(PairRule(log: Log()))
            _ = rule.value
            var current: AnyAttribute?
            var updating: UInt64 = 0
            AnyRuleContext(attribute: rule.identifier).update {
                _ = source.value
                current = AnyAttribute.current
                updating = graph.counter(for: .threadUpdating)
            }
            #expect(updating == 1)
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
        let subgraph = Subgraph(graph: other)
        let kept = subgraph.apply { Attribute(PairRule(log: otherLog)) }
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
        withExtendedLifetime((other, subgraph)) {}
    }

    @Test
    func countsNodesSubgraphsUpdatesAndChanges() {
        withGraph { graph in
            let source = Attribute(value: 1)
            let inner = Attribute(IncrementRule(source: source))
            let outer = Attribute(IncrementRule(source: inner))
            #expect(graph.counter(for: .nodes) == 3)
            let child = Subgraph(graph: graph)
            child.apply { _ = Attribute(value: 0) }
            #expect(graph.counter(for: .subgraphs) == 2)
            child.invalidate()
            #expect(graph.counter(for: .subgraphs) == 1)
            #expect(graph.counter(for: .createdSubgraphs) == 2)
            #expect(graph.counter(for: .nodes) == 3)
            #expect(graph.counter(for: .createdNodes) == 4)

            let before = [CounterQueryType.transactions, .updates, .changes].map { graph.counter(for: $0) }
            _ = outer.value
            let after = [CounterQueryType.transactions, .updates, .changes].map { graph.counter(for: $0) }
            #expect(zip(after, before).map { $0 - $1 } == [1, 2, 2])
            source.value = 2
            #expect(graph.counter(for: .changes) == after[2] + 1)
            #expect(graph.counter(for: .graphID) != 0)
            #expect(graph.counter(for: .contextID) != Graph(shared: graph).counter(for: .contextID))
        }
    }

    @Test
    func tellsWhetherTheThreadIsUpdating() {
        withGraph { graph in
            let other = Graph(shared: graph)
            let log = Log()
            let rule = Attribute(UpdatingRule(graph: graph, other: other, log: log))
            #expect(graph.counter(for: .threadUpdating) == 0)
            _ = rule.value
            #expect(log.counters == [1, 1, 0, 1])
            #expect(graph.counter(for: .threadUpdating) == 0)
        }
    }

    @Test
    func needsAnUpdateFromTheRequestToTheNextOne() {
        withGraph { graph in
            let rule = Attribute(IncrementRule(source: Attribute(value: 1)))
            #expect(graph.counter(for: .needsUpdate) == 0)
            graph.setNeedsUpdate()
            #expect(graph.counter(for: .needsUpdate) == 1)
            #expect(graph.counter(for: .contextNeedsUpdate) == 1)
            #expect(Graph(shared: graph).counter(for: .contextNeedsUpdate) == 0)
            _ = rule.value
            #expect(graph.counter(for: .needsUpdate) == 0)
            #expect(graph.counter(for: .contextNeedsUpdate) == 0)
        }
    }

    @Test
    func countsTheUpdatesPassedToTheMainThreadHandler() {
        withGraph { graph in
            let source = Attribute(value: 1)
            let rule = Attribute(IncrementRule(source: source))
            _ = rule.value
            let background = Attribute(BackgroundRule(source: source))
            graph.withMainThreadHandler({ $0() }) { _ = background.value }
            #expect(graph.mainUpdates == 0)
            source.value = 2
            graph.withMainThreadHandler({ $0() }) { _ = rule.value }
            #expect(graph.mainUpdates == 1)
        }
    }

    @Test
    func keepsInvalidatedAttributesUntilTheDeferringEnds() {
        withGraph { graph in
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 1) }
            graph.withoutSubgraphInvalidation {
                graph.withoutSubgraphInvalidation { child.invalidate() }
                #expect(attribute.identifier.hasValue)
            }
            #expect(!attribute.identifier.hasValue)
        }
    }

    @Test
    func theEndOfOneDeferralKeepsTheHoldOfAnother() {
        withGraph { graph in
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 1) }
            nonisolated(unsafe) let shared = graph
            let begun = DispatchSemaphore(value: 0)
            let finish = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            graph.withoutSubgraphInvalidation {
                Thread {
                    shared.withoutSubgraphInvalidation {
                        begun.signal()
                        finish.wait()
                    }
                    finished.signal()
                }.start()
                begun.wait()
            }
            child.invalidate()
            #expect(attribute.identifier.hasValue)
            finish.signal()
            finished.wait()
            #expect(!attribute.identifier.hasValue)
        }
    }

    @Test
    func invalidatingAllValuesLeavesTheRunningRuleItsValue() {
        withGraph { graph in
            let log = Log()
            Attribute(InvalidatingRule(graph: graph, log: log)).updateValue()
            #expect(log.runs == 1)
        }
    }

    @Test
    func aSubgraphUpdateIsOneTransaction() {
        withGraph { graph in
            let subgraph = Subgraph(graph: graph)
            let flags = AnyAttribute.Flags(rawValue: 1)
            subgraph.apply {
                let source = Attribute(value: 1)
                for _ in 0 ..< 2 {
                    Attribute(IncrementRule(source: source)).flags = flags
                }
            }
            let before = graph.counter(for: .transactions)
            subgraph.update(flags: flags)
            #expect(graph.counter(for: .transactions) == before + 1)
        }
    }

    #if os(Linux) || os(macOS)
    @Test
    func validatingAnotherTypeAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            withExtendedLifetime(graph) {
                Subgraph(graph: graph).apply {
                    let source = Attribute(value: 1)
                    Attribute<String>(identifier: source.identifier).validate()
                }
            }
        }
    }
    #endif
}
