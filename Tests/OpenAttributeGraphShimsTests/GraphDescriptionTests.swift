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

/// The text of a description of the C functions, which the caller owns.
func takeDescription(_ text: UnsafeMutablePointer<CChar>) -> String {
    defer { free(text) }
    return String(cString: text)
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphDescriptionTests {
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
}
