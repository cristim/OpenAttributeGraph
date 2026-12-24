//
//  ReadRecorderTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var owner = 0
    var child = 0
    var size = 0
    var changed: [Bool] = []
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct ChangedRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        let (read, changed) = $source.changedValue()
        log.changed.append(changed)
        value = read
    }
}

private struct HiddenOutputRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int

    mutating func updateValue() {
        let read = source
        Graph.withoutUpdate { value = read }
    }
}

private struct Proxy {
    var owner: AnyAttribute
    var size: Attribute<Int>
    var seed: Int
}

/// Like the child rule of GeometryReader: every evaluation hands out a new proxy that reads as this attribute.
private struct OwnerRule: StatefulRule {
    typealias Value = Proxy

    let size: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        value = Proxy(owner: attribute.identifier, size: size, seed: log.owner)
    }
}

private struct DoubleRule: Rule, Hashable {
    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

/// Reads the size through the proxy, as a view body that uses a GeometryProxy does.
private func makeChild(of proxy: Attribute<Proxy>, log: Log) -> Attribute<Int> {
    Attribute(BodyRule {
        log.child += 1
        let current = proxy.value
        return Graph.withoutUpdate { AnyRuleContext(attribute: current.owner)[current.size] }
    })
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ReadRecorderTests {
    @Test
    func theChildOfAProxyUpdatesBecauseItsOwnerDoes() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let size = Attribute(value: 1)
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            size.value = 2
            #expect(child.value == 2)
            #expect(child.value == 2)
            #expect(log.owner == 2)
            #expect(log.child == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anInputThatChangesDuringTheReadCostsOneMorePass() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let size = Attribute(BodyRule {
                log.size += 1
                return source.value
            })
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            // Evaluating the size for the child marks the owner, which already ran, stale again.
            source.value = 5
            #expect(child.value == 5)
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [2, 2, 2])

            _ = proxy.value
            #expect(child.value == 5)
            _ = proxy.value
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [3, 3, 2])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForARuleThatIsNotRunningLeavesTheChangeForIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(ChangedRule(source: source, log: log))
            let context = AnyRuleContext(attribute: rule.identifier)
            #expect(rule.value == 1)
            #expect(context.changedValue(of: source).changed == false)

            source.value = 2
            #expect(context.changedValue(of: source).changed == true)
            #expect(rule.value == 2)
            #expect(log.changed == [true, true])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForAMissingRuleRecordsNothing() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            let gone = child.apply { Attribute(value: 0) }
            child.invalidate()
            let reader = Attribute(BodyRule {
                AnyRuleContext(attribute: gone.identifier)[source] + AnyRuleContext(attribute: .nil)[source]
            })
            #expect(reader.value == 2)

            source.value = 5
            #expect(reader.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadIsAnInputOfItsOwner() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let owner = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            let reader = Attribute(BodyRule {
                log.child += 1
                return DoubleRule(source: source).cachedValue(owner: owner.identifier)
            })
            #expect(owner.value == 1)
            #expect(reader.value == 2)

            source.value = 3
            #expect(owner.value == 2)
            #expect(reader.value == 2)
            #expect(log.child == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideWithoutUpdateIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let shown = Attribute(value: 10)
            let hidden = Attribute(value: 1)
            let cached = Attribute(value: 1)
            let rule = Attribute(BodyRule {
                log.owner += 1
                return shown.value + Graph.withoutUpdate {
                    hidden.value + DoubleRule(source: cached).cachedValue(owner: nil)
                }
            })
            #expect(rule.value == 13)

            hidden.value = 2
            cached.value = 3
            #expect(rule.value == 13)
            #expect(log.owner == 1)

            shown.value = 20
            #expect(rule.value == 28)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideSubgraphApplyIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let applied = Subgraph(graph: graph)
            let rule = Attribute(BodyRule { applied.apply { source.value } })
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleEvaluatedInsideWithoutUpdateStillRecordsItsInputs() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let inner = Attribute(BodyRule { source.value })
            let outer = Attribute(BodyRule { Graph.withoutUpdate { inner.value } })
            #expect(outer.value == 1)

            source.value = 2
            #expect(inner.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOutputSetInsideWithoutUpdateIsKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let rule = Attribute(HiddenOutputRule(source: source))
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }
}
