//
//  CachedValueTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
}

private struct DoubleRule: Rule, Hashable {
    let source: Attribute<Int>
    let log: Log

    var value: Int {
        log.runs += 1
        return source.value * 2
    }

    static func == (lhs: DoubleRule, rhs: DoubleRule) -> Bool {
        lhs.source == rhs.source
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(source)
    }
}

private struct ReadingRule: Rule {
    let cached: DoubleRule

    var value: Int { cached.cachedValue(owner: nil) }
}

private struct OwnerReadingRule: Rule {
    let cached: DoubleRule
    let owner: AnyAttribute

    var value: Int { cached.cachedValue(owner: owner) }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct CachedValueTests {
    @Test
    func equalRulesShareOneValuePerSubgraph() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let log = Log()
            let rule = DoubleRule(source: source, log: log)
            #expect(rule.cachedValueIfExists(owner: nil) == nil)
            #expect(rule.cachedValue(owner: nil) == 2)
            #expect(DoubleRule(source: source, log: log).cachedValue(owner: nil) == 2)
            #expect(rule.cachedValueIfExists(owner: nil) == 2)
            #expect(log.runs == 1)
            #expect(DoubleRule(source: Attribute(value: 4), log: log).cachedValue(owner: nil) == 8)
            #expect(log.runs == 2)

            let child = Subgraph(graph: graph)
            let owner = child.apply { Attribute(value: 0) }
            #expect(rule.cachedValueIfExists(owner: owner.identifier) == nil)
            #expect(rule.cachedValue(owner: owner.identifier) == 2)
            #expect(log.runs == 3)
            child.invalidate()
            #expect(rule.cachedValueIfExists(owner: nil) == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedValueWhoseOwnerIsGoneLivesInTheCurrentSubgraph() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            let owner = child.apply { Attribute(value: 0) }
            child.invalidate()
            let rule = DoubleRule(source: source, log: Log())
            #expect(rule.cachedValue(owner: owner.identifier) == 2)
            #expect(rule.cachedValueIfExists(owner: nil) == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleThatReadsACachedValueSeesItChange() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let rule = Attribute(ReadingRule(cached: DoubleRule(source: source, log: Log())))
            #expect(rule.value == 2)
            source.value = 5
            #expect(rule.value == 10)

            let previous = Subgraph.current
            Subgraph.current = nil
            source.value = 6
            #expect(rule.value == 12)
            Subgraph.current = previous
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedValueReadByARuleBelongsToTheOwnersSubgraph() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let cached = DoubleRule(source: Attribute(value: 1), log: Log())
            let reading = Subgraph(graph: graph)
            let owning = Subgraph(graph: graph)
            let owner = owning.apply { Attribute(value: 0) }
            let rule = reading.apply { Attribute(OwnerReadingRule(cached: cached, owner: owner.identifier)) }
            owning.apply { #expect(rule.value == 2) }
            reading.invalidate()
            #expect(cached.cachedValueIfExists(owner: owner.identifier) == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadDoesNotKeepInvalidatedAttributesAlive() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let rule = DoubleRule(source: Attribute(value: 1), log: Log())
            let child = Subgraph(graph: graph)
            let attribute = child.apply { Attribute(value: 0) }
            #expect(rule.cachedValue(owner: nil) == 2)
            #expect(rule.cachedValueIfExists(owner: nil) == 2)
            child.invalidate()
            #expect(!attribute.identifier.hasValue)
        }
        withExtendedLifetime(graph) {}
    }
}
