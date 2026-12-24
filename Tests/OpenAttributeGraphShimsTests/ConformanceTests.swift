//
//  ConformanceTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ConformanceTests {
    @Test
    func graphsAndAttributesCompareByIdentity() {
        let graph = Graph()
        let other = Graph()
        #expect(graph == graph)
        #expect(graph != other)

        let subgraph = Subgraph(graph: graph)
        let (first, second) = subgraph.apply { (Attribute(value: 1).identifier, Attribute(value: 1).identifier) }
        #expect(first == AnyAttribute(rawValue: first.rawValue))
        #expect(first != second)
        #expect(Set([first, second, first]).count == 2)
        withExtendedLifetime((graph, other)) {}
    }
}
