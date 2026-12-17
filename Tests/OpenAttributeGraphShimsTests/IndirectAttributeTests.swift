//
//  IndirectAttributeTests.swift
//  OpenAttributeGraphShimsTests
//

import OpenAttributeGraphShims
import Testing

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct IndirectAttributeTests {
    @Test
    func detachRestoresInitialSource() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let fallback = Attribute(value: 7)
            let firstChild = Attribute(value: 41)
            let secondChild = Attribute(value: 67)
            let indirect = IndirectAttribute(source: fallback)
            #expect(indirect.value == 7)

            indirect.source = firstChild
            #expect(indirect.value == 41)

            indirect.identifier.source = .nil
            #expect(indirect.value == 7)

            fallback.value = 11
            #expect(indirect.value == 11)

            indirect.source = secondChild
            #expect(indirect.value == 67)
        }
    }
}
