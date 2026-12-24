//
//  Graph+Trace.swift
//  OpenAttributeGraph

public import OpenAttributeGraphCxx

extension Graph {
    /// Hands `value` to the `custom_event` callbacks of the graph's traces.
    public func addTraceEvent<A>(_ event: UnsafePointer<Int8>, value: A) {
        withUnsafePointer(to: value) { __OAGGraphAddTraceEvent(self, event, $0, Metadata(A.self)) }
    }

    public func addTraceEvent<A>(_ event: UnsafePointer<Int8>, context: UnsafePointer<A>) {
        __OAGGraphAddTraceEvent(self, event, context, Metadata(A.self))
    }

    /// Counts the mark in the profile and hands it to the `mark_profile` callbacks of all traces.
    public static func markProfile(name: UnsafePointer<Int8>) {
        __OAGGraphMarkProfile(name)
    }

    /// Nil, as `OAGGraphCopyTracePath`: no trace is written to a file.
    public static var tracePath: String? { nil }
}
