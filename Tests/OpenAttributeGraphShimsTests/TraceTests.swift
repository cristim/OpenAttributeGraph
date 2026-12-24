//
//  TraceTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

final class TraceLog {
    var events: [String] = []
    /// Run by the next custom event.
    var action: (() -> Void)?
    var child: Subgraph?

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
        let log = TraceLog.of(context)
        log.events.append("custom \(String(cString: name)) \(number)")
        let action = log.action
        log.action = nil
        action?()
    }
    trace.named_event = { context, _, eventID, _, _, _, _ in
        TraceLog.of(context).events.append("named \(eventID)")
    }
    return trace
}

private struct TracedDoubleRule: Rule {
    @Attribute var input: Int

    var value: Int { input * 2 }
}

private struct TracingRule: StatefulRule {
    typealias Value = Int

    let graph: Graph
    let hidden: Attribute<Int>

    mutating func updateValue() {
        graph.addTraceEvent("hidden", value: hidden)
        value = 1
    }
}

private struct CancellingRule: StatefulRule {
    typealias Value = Int

    @Attribute var input: Int

    mutating func updateValue() {
        let read = input
        if hasValue { __OAGGraphCancelUpdate() }
        value = read
    }
}

/// Events of the graph, its attributes and its subgraphs.
private func graphTrace() -> OAGTrace {
    var trace = recordingTrace()
    trace.begin_update_stack = { context, _ in TraceLog.of(context).events.append("stack") }
    trace.begin_update_graph = { context, _ in TraceLog.of(context).events.append("graph") }
    trace.begin_update_attribute = { context, id in TraceLog.of(context).events.append("update \(id.rawValue)") }
    trace.end_update_attribute = { context, id, changed in
        TraceLog.of(context).events.append("updated \(id.rawValue) \(changed)")
    }
    trace.added_attribute = { context, id in TraceLog.of(context).events.append("added \(id.rawValue)") }
    trace.add_edge = { context, id, input, _ in
        TraceLog.of(context).events.append("edge \(input.rawValue) \(id.rawValue)")
    }
    trace.set_value = { context, id in TraceLog.of(context).events.append("value \(id.rawValue)") }
    trace.set_dirty = { context, id, dirty in TraceLog.of(context).events.append("dirty \(id.rawValue) \(dirty)") }
    trace.created_subgraph = { context, _ in TraceLog.of(context).events.append("subgraph") }
    trace.add_child_subgraph = { context, _, _ in TraceLog.of(context).events.append("child") }
    trace.remove_child_subgraph = { context, _, _ in TraceLog.of(context).events.append("unchild") }
    trace.invalidate_subgraph = { context, _ in TraceLog.of(context).events.append("invalidated") }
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
    func aRemovedTraceIsNotCalled() {
        let graph = Graph()
        let first = TraceLog()
        let second = TraceLog()
        var trace = recordingTrace()
        withExtendedLifetime((graph, first, second)) {
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(first).toOpaque())
            let other = graph.addTrace(&trace, context: Unmanaged.passUnretained(second).toOpaque())
            first.action = { graph.removeTrace(traceID: other) }
            graph.addTraceEvent("e", value: 1)
            graph.removeTrace(traceID: id)
            #expect(second.events == ["begin", "end"])
        }
    }

    @Test
    func lifecycleCallsArriveInsideACallback() {
        let graph = Graph()
        let outer = TraceLog()
        let inner = TraceLog()
        var trace = recordingTrace()
        trace.destroy_graph = { context, _ in TraceLog.of(context).events.append("destroy") }
        withExtendedLifetime((graph, outer, inner)) {
            _ = graph.addTrace(&trace, context: Unmanaged.passUnretained(outer).toOpaque())
            outer.action = {
                var added = recordingTrace()
                let id = graph.addTrace(&added, context: Unmanaged.passUnretained(inner).toOpaque())
                graph.removeTrace(traceID: id)
                graph.invalidate()
            }
            graph.addTraceEvent("e", value: 1)
            #expect(inner.events == ["begin", "end"])
            #expect(outer.events == ["begin", "custom e 1", "destroy", "end"])
        }
    }

    @Test
    func invalidatingFromDestroyGraphTellsEachTraceOnce() {
        let graph = Graph()
        let first = TraceLog()
        let second = TraceLog()
        var trace = recordingTrace()
        trace.destroy_graph = { context, _ in
            let log = TraceLog.of(context)
            log.events.append("destroy")
            let action = log.action
            log.action = nil
            action?()
        }
        withExtendedLifetime((graph, first, second)) {
            _ = graph.addTrace(&trace, context: Unmanaged.passUnretained(first).toOpaque())
            _ = graph.addTrace(&trace, context: Unmanaged.passUnretained(second).toOpaque())
            first.action = { graph.invalidate() }
            graph.invalidate()
            #expect(first.events == ["begin", "destroy", "end"])
            #expect(second.events == ["begin", "destroy", "end"])
        }
    }

    @Test
    func traceRemovedByItsDestroyGraphIsNotCalledAgain() {
        let graph = Graph()
        let log = TraceLog()
        var trace = recordingTrace()
        trace.destroy_graph = { context, _ in
            let log = TraceLog.of(context)
            log.action?()
            log.events.append("removed")
        }
        withExtendedLifetime((graph, log)) {
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
            log.action = { graph.removeTrace(traceID: id) }
            graph.invalidate()
            #expect(log.events == ["begin", "end", "removed"])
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

    @Test
    func traceFollowsUpdatesAndChanges() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = graphTrace()
        withExtendedLifetime((graph, subgraph, log)) {
            subgraph.apply {
                let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
                let input = Attribute(value: 1)
                let doubled = Attribute(TracedDoubleRule(input: input))
                let source = input.identifier.rawValue
                let rule = doubled.identifier.rawValue
                #expect(log.events == ["begin", "added \(source)", "added \(rule)"])
                log.events = []
                #expect(doubled.value == 2)
                for event in ["stack", "graph", "update \(rule)", "edge \(source) \(rule)", "value \(rule)",
                              "updated \(rule) true"] {
                    #expect(log.events.contains(event), "\(event)")
                }
                log.events = []
                input.wrappedValue = 2
                #expect(log.events == ["dirty \(rule) true", "value \(source)"])
                graph.removeTrace(traceID: id)
            }
        }
    }

    @Test
    func traceFollowsSubgraphs() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = graphTrace()
        withExtendedLifetime((graph, parent, log)) {
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
            let child = Subgraph(graph: graph)
            withExtendedLifetime(child) {
                parent.addChild(child)
                parent.removeChild(child)
                parent.addChild(child)
                child.invalidate()
            }
            graph.removeTrace(traceID: id)
            #expect(log.events == ["begin", "subgraph", "child", "unchild", "child", "invalidated", "end"])
        }
    }

    @Test
    func invalidationComesBeforeWhatItDirties() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = graphTrace()
        trace.begin_invalidation = { context, _, id in TraceLog.of(context).events.append("begin \(id.rawValue)") }
        trace.end_invalidation = { context, _, id in TraceLog.of(context).events.append("done \(id.rawValue)") }
        withExtendedLifetime((graph, subgraph, log)) {
            subgraph.apply {
                let input = Attribute(value: 1)
                let doubled = Attribute(TracedDoubleRule(input: input))
                let again = Attribute(TracedDoubleRule(input: doubled))
                #expect(again.value == 4)
                let rule = doubled.identifier.rawValue
                let reader = again.identifier.rawValue
                let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
                log.events = []
                doubled.invalidateValue()
                #expect(log.events == ["begin \(rule)", "dirty \(rule) true", "dirty \(reader) true", "done \(rule)"])
                graph.removeTrace(traceID: id)
            }
        }
    }

    @Test
    func aCancelledRuleStaysDirty() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = graphTrace()
        withExtendedLifetime((graph, subgraph, log)) {
            subgraph.apply {
                let input = Attribute(value: 1)
                let cancelling = Attribute(CancellingRule(input: input))
                #expect(cancelling.value == 1)
                let rule = cancelling.identifier.rawValue
                let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
                input.wrappedValue = 2
                log.events = []
                _ = cancelling.value
                #expect(log.events.filter { $0.hasPrefix("dirty \(rule) ") } ==
                    ["dirty \(rule) false", "dirty \(rule) true"])
                graph.removeTrace(traceID: id)
            }
        }
    }

    @Test
    func prepareTraceReplaysWhatExists() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = graphTrace()
        withExtendedLifetime((graph, parent, child, log)) {
            parent.addChild(child)
            parent.apply {
                let input = Attribute(value: 1)
                let doubled = Attribute(TracedDoubleRule(input: input))
                _ = doubled.value
                let source = input.identifier.rawValue
                let rule = doubled.identifier.rawValue
                let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
                log.action = { __OAGGraphPrepareTrace(graph) }
                graph.addTraceEvent("e", value: 1)
                graph.removeTrace(traceID: id)
                #expect(log.events == ["begin", "custom e 1", "subgraph", "subgraph", "child", "added \(source)",
                                       "added \(rule)", "edge \(source) \(rule)", "end"])
            }
        }
    }

    @Test
    func aCallbackMayReleaseAnInvalidatedSubgraph() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = recordingTrace()
        trace.invalidate_subgraph = { context, _ in
            let log = TraceLog.of(context)
            log.events.append("invalidated")
            log.child = nil
        }
        log.child = Subgraph(graph: graph)
        parent.addChild(log.child!)
        withExtendedLifetime((graph, parent, log)) {
            let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
            parent.invalidate()
            graph.removeTrace(traceID: id)
            // The child is gone before its turn comes.
            #expect(log.events == ["begin", "invalidated", "end"])
        }
    }

    @Test
    func whatATraceCallbackReadsIsNoInput() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let log = TraceLog()
        var trace = recordingTrace()
        trace.custom_event = { context, _, _, value, _ in
            let read = value.load(as: Attribute<Int>.self).value
            TraceLog.of(context).events.append("read \(read)")
        }
        withExtendedLifetime((graph, subgraph, log)) {
            subgraph.apply {
                let hidden = Attribute(value: 1)
                let id = graph.addTrace(&trace, context: Unmanaged.passUnretained(log).toOpaque())
                let rule = Attribute(TracingRule(graph: graph, hidden: hidden))
                #expect(rule.value == 1)
                hidden.wrappedValue = 2
                #expect(rule.value == 1)
                graph.removeTrace(traceID: id)
                #expect(log.events == ["begin", "read 1", "end"])
            }
        }
    }
}
