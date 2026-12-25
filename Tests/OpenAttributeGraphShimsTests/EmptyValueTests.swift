//
//  EmptyValueTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private struct EmptyRule: Rule {
    typealias Value = Void

    var value: Void {}
}

private struct EmptyStatefulRule: StatefulRule {
    typealias Value = Void

    mutating func updateValue() { value = () }
}

/// Sets its output as OpenSwiftUI does for a view's body, with the address Swift gives.
private struct EmptyOutputRule: StatefulRule {
    typealias Value = Void

    mutating func updateValue() {
        withUnsafePointer(to: ()) { Graph.setOutputValue($0) }
    }
}

/// A type without data has no address of its own, and the graph takes a null pointer as "no value".
@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct EmptyValueTests {
    private func count(_ makeAttribute: () -> Attribute<Void>) -> Int {
        // A subgraph does not keep its graph alive.
        let graph = Graph()
        return withExtendedLifetime(graph) {
            Subgraph(graph: graph).apply {
                (0 ..< 100).filter { _ in
                    let attribute = makeAttribute()
                    _ = attribute.changedValue()
                    return attribute.hasValue
                }.count
            }
        }
    }

    @Test
    func anEmptyValueIsAValue() {
        #expect(count { Attribute(value: ()) } == 100)
        #expect(count { Attribute(type: Void.self) } == 0)
        #expect(count {
            let attribute = Attribute(type: Void.self)
            _ = attribute.setValue(())
            return attribute
        } == 100)
    }

    @Test
    func aRuleWithoutDataProducesItsEmptyValue() {
        #expect(count { Attribute(EmptyRule()) } == 100)
        #expect(count { Attribute(EmptyStatefulRule()) } == 100)
        #expect(count { Attribute(EmptyOutputRule()) } == 100)
    }
}
