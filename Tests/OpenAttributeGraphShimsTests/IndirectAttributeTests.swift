//
//  IndirectAttributeTests.swift
//  OpenAttributeGraphShimsTests
//

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
    var changed: [Bool] = []
    var invalidated: [AnyAttribute] = []
}

private struct ReadingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.runs += 1
        let (read, changed) = source.changedValue()
        log.changed.append(changed)
        value = read
    }
}

private struct SkippingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>

    mutating func updateValue() {
        if !hasValue || Graph.anyInputsChanged(excluding: []) {
            value = source.value
        }
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct IndirectAttributeTests {
    @Test
    func detachRestoresInitialSource() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let fallback = Attribute(value: 7)
            let firstChild = Attribute(value: 41)
            let secondChild = Attribute(value: 67)
            let indirect = IndirectAttribute(source: fallback)
            #expect(indirect.value == 7)

            indirect.source = firstChild
            #expect(indirect.value == 41)

            indirect.identifier.source = .nil
            #expect(indirect.value == 7)

            fallback.value = 11
            #expect(indirect.value == 11)

            indirect.source = secondChild
            #expect(indirect.value == 67)
        }
    }

    @Test
    func resetRestoresTheInitialSource() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let indirect = IndirectAttribute(source: Attribute(value: 7))
                #expect(indirect.attribute.identifier == indirect.identifier)
                indirect.source = Attribute(value: 41)
                #expect(indirect.attribute.value == 41)
                indirect.resetSource()
                #expect(indirect.attribute.value == 7)

                let identifier = __OAGGraphCreateIndirectAttribute3(Attribute(value: 1).identifier, 8)
                let other = Attribute<Int>(identifier: identifier)
                #expect(other.value == 1)
                __OAGGraphSetIndirectAttribute2(identifier, Attribute(value: 2).identifier)
                #expect(other.value == 2)
                __OAGGraphResetIndirectAttribute(identifier)
                #expect(other.value == 1)
            }
        }
    }

    @Test
    func rulesThatReadItSeeTheNewSource() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            let log = Log()
            let rule = Attribute(ReadingRule(source: indirect.projectedValue, log: log))
            let outer = Attribute(ReadingRule(source: rule, log: Log()))
            let skipping = Attribute(SkippingRule(source: indirect.projectedValue))
            #expect(outer.value == 1)
            #expect(skipping.value == 1)

            let second = Attribute(value: 2)
            indirect.source = second
            #expect(outer.value == 2)
            #expect(skipping.value == 2)
            #expect(log.changed == [true, true])

            indirect.source = second
            _ = rule.value
            #expect(log.runs == 2)

            indirect.identifier.source = .nil
            #expect(outer.value == 1)
            indirect.source = second
            #expect(outer.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func rulesSeeTheDefaultSourceAfterTheSourceIsDestroyed() {
        let graph = Graph()
        let child = Subgraph(graph: graph)
        Subgraph(graph: graph).apply {
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            indirect.source = child.apply { Attribute(value: 2) }
            let rule = Attribute(ReadingRule(source: indirect.projectedValue, log: Log()))
            #expect(rule.value == 2)
            child.invalidate()
            #expect(rule.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func changingTheSourceTellsTheHostOnce() {
        let graph = Graph()
        let log = Log()
        graph.onInvalidation { log.invalidated.append($0) }
        Subgraph(graph: graph).apply {
            let indirect = IndirectAttribute(source: Attribute(value: 1))
            let second = Attribute(value: 2)
            indirect.source = second
            indirect.source = second
            #expect(log.invalidated == [indirect.identifier])
        }
        withExtendedLifetime(graph) {}
    }
}
