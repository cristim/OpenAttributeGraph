//
//  GraphEntryPointTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
}

private struct DependingRule: StatefulRule {
    typealias Value = Int

    let dependency: AnyAttribute
    let log: Log

    mutating func updateValue() {
        log.runs += 1
        __OAGGraphRegisterDependency(dependency)
        value = log.runs
    }
}

private struct HiddenReadingRule: StatefulRule {
    typealias Value = Int

    @Attribute var input: Int

    mutating func updateValue() {
        var read = 0
        withoutUpdate { read = input }
        value = read
    }
}

private final class Token {
    let factor = 2
}

private struct CountedRule: _AttributeBody {}

private struct InternedRule: _AttributeBody {
    var seed: Int
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct GraphEntryPointTests {
    @Test
    func registeredDependencyMakesTheRuleStale() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let rule = Attribute(DependingRule(dependency: $input.identifier, log: Log()))
                #expect(rule.value == 1)
                #expect(rule.value == 1)
                input = 2
                #expect(rule.value == 2)
            }
        }
    }

    @Test
    func readWithoutUpdateIsNoInput() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let rule = Attribute(HiddenReadingRule(input: $input))
                #expect(rule.value == 1)
                input = 2
                #expect(rule.value == 1)
            }
        }
    }

    @Test
    func retainedClosureKeepsItsContext() {
        weak var weakToken: Token?
        let storage: _OAGClosureStorage
        do {
            let token = Token()
            weakToken = token
            storage = retainClosure { _, _ in _ = token }
        }
        #expect(weakToken != nil)
        releaseClosure(storage)
        #expect(weakToken == nil)
    }

    @Test
    func mainThreadHandlerEntryPointRunsRulesThroughTheHandler() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let rule = Attribute(DependingRule(dependency: Attribute(value: 1).identifier, log: Log()))
                var handled = 0
                _withMainThreadHandler(graph, { #expect(rule.value == 1) }, { work in
                    handled += 1
                    work()
                })
                #expect(handled == 1)
            }
        }
    }

    #if os(Linux) || os(macOS)
    @Test
    func creatingWithoutASubgraphAborts() async {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let graph = Graph()
            withExtendedLifetime(graph) {
                var body = 0
                _ = createAttribute(unsafeBitCast(Int.self as Any.Type, to: Int.self), &body, nil)
            }
        }
    }
    #endif

    #if OPENATTRIBUTEGRAPH_TEST_HOOKS
    // Creating an attribute and `typeIndex`'s users retain and release an index: an interned type is not counted.
    @Test
    func internedTypeIsNotReferenceCounted() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let type = UnsafeMutablePointer<_AttributeType>.allocate(capacity: 1)
        defer { type.deallocate() }
        UnsafeMutableRawPointer(type).initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<_AttributeType>.stride)
        type.pointee.value_id = Metadata(Int.self)
        type.pointee.update = retainClosure { _, _ in }
        defer { releaseClosure(type.pointee.update) }
        let index = _internAttributeType(graph.graphContext, Metadata(CountedRule.self)) { UnsafePointer(type) }
        let count = ruleTypeRetainCount(index)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let body = CountedRule()
                _ = withUnsafePointer(to: body) { createAttribute(index, $0, nil) }
                #expect(ruleTypeRetainCount(index) == count)
                releaseRuleType(index)
                #expect(ruleTypeRetainCount(index) == count)
            }
        }
    }
    #endif

    @Test
    func internedTypeIsMadeOnceAndCreatesAttributes() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let type = UnsafeMutablePointer<_AttributeType>.allocate(capacity: 1)
        defer { type.deallocate() }
        UnsafeMutableRawPointer(type).initializeMemory(as: UInt8.self, repeating: 0, count: MemoryLayout<_AttributeType>.stride)
        type.pointee.value_id = Metadata(Int.self)
        weak var weakToken: Token?
        var made = 0
        var indices: [Int] = []
        do {
            let token = Token()
            weakToken = token
            type.pointee.update = retainClosure { body, _ in
                var value = body.assumingMemoryBound(to: InternedRule.self).pointee.seed * token.factor
                Graph.setOutputValue(&value)
            }
            for _ in 0 ..< 2 {
                indices.append(_internAttributeType(graph.graphContext, Metadata(InternedRule.self)) {
                    made += 1
                    return UnsafePointer(type)
                })
            }
            releaseClosure(type.pointee.update)
        }
        #expect(weakToken != nil)
        #expect(made == 1)
        #expect(indices[0] == indices[1])
        #expect(indices[0] == Int(UInt32(truncatingIfNeeded: indices[0])))
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let body = InternedRule(seed: 21)
                let attribute = withUnsafePointer(to: body) { createAttribute(indices[0], $0, nil) }
                #expect(Attribute<Int>(identifier: attribute).value == 42)
            }
        }
    }
}

@_silgen_name("OAGGraphCreateAttribute")
private func createAttribute(_ index: Int, _ body: UnsafeRawPointer, _ value: UnsafeRawPointer?) -> AnyAttribute

@_silgen_name("OAGGraphWithoutUpdate")
private func withoutUpdate(_ body: () -> Void)

@_silgen_name("OAGRetainClosure")
private func retainClosure(_ body: @escaping (UnsafeMutableRawPointer, AnyAttribute) -> Void) -> _OAGClosureStorage

@_silgen_name("OAGReleaseClosure")
private func releaseClosure(_ closure: _OAGClosureStorage)

#if OPENATTRIBUTEGRAPH_TEST_HOOKS
@_silgen_name("OAGRuleTypeRetainCountForTesting")
private func ruleTypeRetainCount(_ index: Int) -> Int

@_silgen_name("OAGSwiftReleaseRuleType")
private func releaseRuleType(_ index: Int)
#endif
