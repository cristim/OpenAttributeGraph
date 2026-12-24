//
//  ProfileTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

/// The count and duration of an event or mark in the graph's JSON description.
private func total(_ graph: Graph, _ kind: String, _ name: String) throws -> (count: Int, nanoseconds: Int)? {
    let text = takeDescription(__OAGGraphCopyJSONDescription(graph, false, 0))
    let json = try JSONSerialization.jsonObject(with: Data(text.utf8))
    let profile = try #require((json as? [String: Any])?["profile"] as? [String: Any])
    let entries = try #require(profile[kind] as? [[String: Any]])
    guard let entry = entries.first(where: { $0["name"] as? String == name }) else { return nil }
    return (entry["count"] as! Int, entry["duration_ns"] as! Int)
}

// Serialized, and no other test profiles: the marks and the state of all graphs are of the process.
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag), .serialized)
struct ProfileTests {
    @Test
    func eventsAccumulateWhileTheGraphIsProfiled() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var identifier: AnyAttribute?
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply { identifier = Attribute(value: 1).identifier }
        }
        let attribute = try #require(identifier)
        try withExtendedLifetime((graph, subgraph)) {
            func event() {
                __OAGGraphBeginProfileEvent(attribute, "layout")
                usleep(1000)
                __OAGGraphEndProfileEvent(attribute, "layout")
            }
            #expect(!__OAGGraphIsProfilingEnabled(graph))
            event()
            graph.startProfiling()
            #expect(__OAGGraphIsProfilingEnabled(graph))
            event()
            event()
            graph.stopProfiling()
            event()
            let layout = try total(graph, "events", "layout")
            #expect(layout?.count == 2)
            #expect((layout?.nanoseconds ?? 0) >= 2_000_000)
            graph.resetProfile()
            let after = try total(graph, "events", "layout")
            #expect(after == nil)
        }
    }

    @Test
    func eventsWithoutAnEndAreForgotten() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var identifier: AnyAttribute?
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply { identifier = Attribute(value: 1).identifier }
        }
        let attribute = try #require(identifier)
        try withExtendedLifetime((graph, subgraph)) {
            graph.startProfiling()
            __OAGGraphBeginProfileEvent(attribute, "lost")
            for _ in 0 ..< 256 { __OAGGraphBeginProfileEvent(attribute, "open") }
            __OAGGraphEndProfileEvent(attribute, "lost")
            graph.stopProfiling()
            let lost = try total(graph, "events", "lost")
            #expect(lost == nil)
        }
    }

    @Test
    func anEndAfterStoppingClosesTheEvent() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        var identifier: AnyAttribute?
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply { identifier = Attribute(value: 1).identifier }
        }
        let attribute = try #require(identifier)
        try withExtendedLifetime((graph, subgraph)) {
            graph.startProfiling()
            __OAGGraphBeginProfileEvent(attribute, "gap")
            graph.stopProfiling()
            __OAGGraphEndProfileEvent(attribute, "gap")
            __OAGGraphBeginProfileEvent(attribute, "gap")
            graph.startProfiling()
            __OAGGraphEndProfileEvent(attribute, "gap")
            graph.stopProfiling()
            let gap = try total(graph, "events", "gap")
            #expect(gap == nil)
        }
    }

    @Test
    func marksCountTheTimeSinceThePreviousOne() throws {
        let graph = Graph()
        Graph.resetProfile()
        Graph.markProfile(name: "ignored")
        Graph.startProfiling()
        usleep(1000)
        Graph.markProfile(name: "frame")
        usleep(1000)
        Graph.markProfile(name: "frame")
        Graph.stopProfiling()
        try withExtendedLifetime(graph) {
            let frame = try total(graph, "marks", "frame")
            #expect(frame?.count == 2)
            #expect((frame?.nanoseconds ?? 0) >= 2_000_000)
            let ignored = try total(graph, "marks", "ignored")
            #expect(ignored == nil)
        }
    }

    @Test
    func aNameThatIsNoUTF8KeepsTheDescription() throws {
        let graph = Graph()
        Graph.startProfiling()
        let name: [CChar] = [0x61, -1, 0x62, 0]
        name.withUnsafeBufferPointer { Graph.markProfile(name: $0.baseAddress!) }
        Graph.stopProfiling()
        try withExtendedLifetime(graph) {
            let entry = try total(graph, "marks", "a\u{fffd}b")
            #expect(entry?.count == 1)
        }
    }
}
