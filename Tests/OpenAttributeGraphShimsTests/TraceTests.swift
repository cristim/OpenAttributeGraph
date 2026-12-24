//
//  TraceTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag), .serialized)
struct TraceTests {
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
}
