//
//  AttributeNameTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var outputs: [Int?] = []
    var modified: [Bool] = []
    var bodyChanged: [Bool] = []
}

private struct RecordingRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        log.outputs.append(hasValue ? value : nil)
        log.modified.append(AnyAttribute.currentWasModified)
        log.bodyChanged.append(bodyChanged)
        value = source
    }
}

private struct ConstantRule: Rule {
    var value: Int { 5 }
}

private struct SeedVisitor: AttributeBodyVisitor {
    var seeds: [Int] = []

    mutating func visit<Body: _AttributeBody>(body: UnsafePointer<Body>) {
        guard Body.self == SeededRule.self else { return }
        seeds.append(UnsafeRawPointer(body).load(as: SeededRule.self).seed)
    }
}

private struct SeededRule: Rule {
    let seed: Int

    var value: Int { seed }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct AttributeNameTests {
    @Test
    func initialValueIsTheOutputUntilTheRuleStores() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let rule = Attribute(RecordingRule(source: $input, log: log), initialValue: 3)
                #expect(rule.value == 1)
                input = 2
                #expect(rule.value == 2)
                #expect(log.outputs == [3, 1])
                #expect(log.modified == [false, true])

                let constant = Attribute(ConstantRule(), initialValue: 4)
                #expect(constant.hasValue)
                #expect(constant.value == 5)
            }
        }
    }

    @Test
    func mutatedBodyIsReportedToOneEvaluation() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let rule = Attribute(RecordingRule(source: $input, log: log))
                #expect(rule.value == 1)
                rule.mutateBody(as: RecordingRule.self, invalidating: true) { _ in }
                #expect(rule.value == 1)
                input = 2
                #expect(rule.value == 2)
                #expect(log.bodyChanged == [false, true, false])
            }
        }
    }

    @Test
    func optionalAndWeakNames() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let attribute = Attribute(value: 1)
                let weak = AnyWeakAttribute(attribute.identifier)
                #expect(AnyOptionalAttribute(weak).attribute == attribute.identifier)
                #expect(weak.description == attribute.identifier.description)
                #expect(attribute.subgraphOrNil === subgraph)
            }
        }
        #expect(_External.comparisonMode == .equatableAlways)
        #expect(_External.flags == [])
        #expect(OAGComparisonPriority.low.rawValue < OAGComparisonPriority.default.rawValue)
        #expect(OAGComparisonPriority.default.rawValue < OAGComparisonPriority.high.rawValue)
    }

    @Test
    func visitorGetsTheBodyOfTheRule() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                var visitor = SeedVisitor()
                Attribute(SeededRule(seed: 6)).visitBody(&visitor)
                #expect(visitor.seeds == [6])
            }
        }
    }
}
