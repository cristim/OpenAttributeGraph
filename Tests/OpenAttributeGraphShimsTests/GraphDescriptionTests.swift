//
//  GraphDescriptionTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private struct SumRule: Rule {
    @Attribute var input: Int

    var value: Int { input + 40 }
}

private struct StackRule: StatefulRule {
    typealias Value = String

    mutating func updateValue() {
        value = Graph.stackDescription(maxFrames: 1)
    }
}

private struct OuterRule: Rule {
    @Attribute var inner: String
    let maxFrames: Int

    var value: String { inner + Graph.stackDescription(maxFrames: maxFrames) }
}

private final class FrameLog {
    var frames: [String?] = []
}

private struct FrameRule: StatefulRule {
    typealias Value = Int

    @Attribute var first: Int
    @Attribute var second: Int
    let log: FrameLog

    mutating func updateValue() {
        log.frames = (0 ... 1).map { __OAGGraphCopyFrameDescription($0).map(takeDescription) }
        value = first + second
    }
}

/// The text of a description of the C functions, which the caller owns.
func takeDescription(_ text: UnsafeMutablePointer<CChar>) -> String {
    defer { free(text) }
    return String(cString: text)
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphDescriptionTests {
    @Test
    func aFrameTellsWhichInputsChanged() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = FrameLog()
        var ids: [Int] = []
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let first = Attribute(value: 1)
                let second = Attribute(value: 2)
                let rule = Attribute(FrameRule(first: first, second: second, log: log))
                #expect(rule.value == 3)
                first.wrappedValue = 5
                #expect(rule.value == 7)
                ids = [rule, first, second].map { Int($0.identifier.rawValue) }
            }
        }
        #expect(log.frames.count == 2)
        #expect(log.frames.last == .some(nil))
        let text = try #require(log.frames.first ?? nil)
        let frame = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let inputs = try #require(frame["inputs"] as? [[String: Any]])
        #expect(frame["node-id"] as? Int == ids[0])
        #expect(inputs.map { $0["id"] as? Int } == [ids[1], ids[2]])
        #expect(inputs.map { $0["changed"] as? Bool } == [true, false])
    }

    @Test
    func graphvizNamesAttributesEdgesAndValues() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let input = Attribute(value: 2)
                let sum = Attribute(SumRule(input: input))
                _ = sum.value
                let source = input.identifier.rawValue
                let rule = sum.identifier.rawValue
                let text = graph.graphvizDescription(includeValues: true)
                #expect(text.hasPrefix("digraph {\n"))
                #expect(text.contains("_\(rule) [label=\"\(rule): Int\\n42\"];"))
                #expect(text.contains("_\(source) -> _\(rule);"))
                #expect(!graph.graphvizDescription(includeValues: false).contains("\\n42"))
                let cut = takeDescription(__OAGGraphCopyDotDescription(graph, true, 1))
                #expect(cut.contains("\\n4...\""))
            }
        }
    }

    @Test
    func jsonListsNodesAndEdges() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var text = ""
        var ids: [UInt32] = []
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let input = Attribute(value: "a \"quoted\"\nline")
                let count = Attribute(value: 2)
                let sum = Attribute(SumRule(input: count))
                _ = sum.value
                ids = [input.identifier.rawValue, count.identifier.rawValue, sum.identifier.rawValue]
                text = takeDescription(__OAGGraphCopyJSONDescription(graph, true, 0))
            }
        }
        let json = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let graphs = try #require((json as? [String: Any])?["graphs"] as? [[String: Any]])
        let nodes = try #require(graphs.first?["nodes"] as? [[String: Any]])
        let edges = try #require(graphs.first?["edges"] as? [[String: Any]])
        #expect(nodes.compactMap { $0["id"] as? Int } == ids.map(Int.init))
        #expect(nodes.first?["value"] as? String == "a \"quoted\"\nline")
        #expect(edges.map { [$0["src"] as? Int, $0["dst"] as? Int] } == [[Int(ids[1]), Int(ids[2])]])
    }

    @Test
    func stackListsTheRunningRulesInnermostFirst() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let inner = Attribute(StackRule())
                let outer = Attribute(OuterRule(inner: inner, maxFrames: 4))
                let lines = outer.value.split(separator: "\n")
                let first = "#0 \(inner.identifier.rawValue) "
                #expect(lines.count == 3)
                // The inner rule ran inside the outer one, which then asks again alone.
                #expect(lines.first?.hasPrefix(first) == true)
                #expect(lines.dropFirst().first == "... 1 more")
                #expect(lines.dropFirst(2).first?.hasPrefix("#0 \(outer.identifier.rawValue) ") == true)
                #expect(Graph.stackDescription(maxFrames: 4).isEmpty)
            }
        }
    }
}
