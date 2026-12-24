//
//  TraceTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

final class TraceLog {
    var events: [String] = []

    static func of(_ context: UnsafeMutableRawPointer?) -> TraceLog {
        Unmanaged<TraceLog>.fromOpaque(context!).takeUnretainedValue()
    }
}

/// A trace that records into the log the events these tests look for.
func recordingTrace() -> OAGTrace {
    var trace = OAGTrace()
    trace.begin_trace = { context, _ in TraceLog.of(context).events.append("begin") }
    trace.end_trace = { context, _ in TraceLog.of(context).events.append("end") }
    trace.custom_event = { context, _, name, value, type in
        let number = type.type == Int.self ? "\(value.load(as: Int.self))" : "?"
        TraceLog.of(context).events.append("custom \(String(cString: name)) \(number)")
    }
    trace.named_event = { context, _, eventID, _, _, _, _ in
        TraceLog.of(context).events.append("named \(eventID)")
    }
    return trace
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag), .serialized)
struct TraceTests {
    @Test
    func traceReceivesCustomEventsUntilRemoved() {
        let graph = Graph()
        let log = TraceLog()
        var trace = recordingTrace()
        let context = Unmanaged.passUnretained(log).toOpaque()
        withExtendedLifetime((graph, log)) {
            #expect(!__OAGGraphIsTracingActive(graph))
            let id = graph.addTrace(&trace, context: context)
            #expect(__OAGGraphIsTracingActive(graph))
            graph.addTraceEvent("value", value: 3)
            var number = 4
            withUnsafePointer(to: &number) { graph.addTraceEvent("context", context: $0) }
            graph.removeTrace(traceID: id)
            graph.addTraceEvent("late", value: 5)
            #expect(log.events == ["begin", "custom value 3", "custom context 4", "end"])
            #expect(!__OAGGraphIsTracingActive(graph))
        }
    }

    @Test
    func setTraceReplacesOnlyTheSetOne() {
        let graph = Graph()
        let added = TraceLog()
        let first = TraceLog()
        let second = TraceLog()
        var trace = recordingTrace()
        withExtendedLifetime((graph, added, first, second)) {
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(added).toOpaque())
            __OAGGraphSetTrace(graph, &trace, Unmanaged.passUnretained(first).toOpaque())
            __OAGGraphSetTrace(graph, &trace, Unmanaged.passUnretained(second).toOpaque())
            __OAGGraphResetTrace(graph)
            graph.addTraceEvent("e", value: 1)
            graph.removeTrace(traceID: id)
            #expect(first.events == ["begin", "end"])
            #expect(second.events == ["begin", "end"])
            #expect(added.events == ["begin", "custom e 1", "end"])
        }
    }

    @Test
    func namedEventsAreRegistered() throws {
        let event = __OAGGraphRegisterNamedTraceEvent("layout", "tests")
        #expect(event != 0)
        #expect(__OAGGraphRegisterNamedTraceEvent("layout", "tests") == event)
        #expect(__OAGGraphRegisterNamedTraceEvent("layout", nil) != event)
        let name = try #require(__OAGGraphGetTraceEventName(event))
        let subsystem = try #require(__OAGGraphGetTraceEventSubsystem(event))
        #expect(String(cString: name) == "layout")
        #expect(String(cString: subsystem) == "tests")
        #expect(__OAGGraphGetTraceEventName(0) == nil)
    }

    @Test
    func namedEventsAreDelivered() {
        let graph = Graph()
        let log = TraceLog()
        var trace = recordingTrace()
        withExtendedLifetime((graph, log)) {
            #expect(!__OAGGraphTraceEventEnabled())
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
            #expect(__OAGGraphTraceEventEnabled())
            __OAGGraphAddNamedTraceEvent(graph, 7, 0, nil, nil, 0)
            graph.removeTrace(traceID: id)
            #expect(log.events == ["begin", "named 7", "end"])
        }
    }

    @Test
    func invalidationEndsTheTrace() {
        let graph = Graph()
        let log = TraceLog()
        var trace = recordingTrace()
        trace.destroy_graph = { context, _ in TraceLog.of(context).events.append("destroy") }
        withExtendedLifetime((graph, log)) {
            _ = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
            graph.invalidate()
            #expect(log.events == ["begin", "destroy", "end"])
        }
    }
}
