//
//  SearchTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

// Adds up whatever `inputs` returns at the time of the evaluation.
private struct SumRule: Rule {
    let inputs: () -> [Attribute<Int>]

    var value: Int {
        inputs().reduce(0) { $0 + $1.wrappedValue }
    }
}

private func sum(_ inputs: Attribute<Int>...) -> Attribute<Int> {
    Attribute(SumRule { inputs })
}

private func visited(from start: AnyAttribute, _ options: SearchOptions) -> [AnyAttribute] {
    var result: [AnyAttribute] = []
    #expect(!start.breadthFirstSearch(options: options) {
        result.append($0)
        return false
    })
    return result
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SearchTests {
    @Test
    func visitsADiamondBreadthFirstOnce() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let top = Attribute(value: 1)
            let left = sum(top)
            let right = sum(top)
            let bottom = sum(left, right)
            let last = sum(bottom)
            #expect(last.value == 2)

            let ids = [top, left, right, bottom, last].map(\.identifier)
            #expect(visited(from: ids[0], .searchOutputs) == ids)
            #expect(visited(from: ids[4], .searchInputs) == [ids[4], ids[3], ids[1], ids[2], ids[0]])
            #expect(visited(from: ids[1], []) == [ids[1]])
            #expect(Set(visited(from: ids[1], [.searchInputs, .searchOutputs])) == Set(ids))
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func stopsWhenTheBodyReturnsTrue() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let source = Attribute(value: 1)
            let reader = sum(source)
            let last = sum(reader)
            #expect(last.value == 1)

            var result: [AnyAttribute] = []
            #expect(source.identifier.breadthFirstSearch(options: .searchOutputs) {
                result.append($0)
                return $0 == reader.identifier
            })
            #expect(result == [source.identifier, reader.identifier])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func followsOutputsIntoOtherSubgraphsAndSkipsDestroyedOnes() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let source = parent.apply { Attribute(value: 1) }
        let reader = child.apply { sum(source) }
        let outer = parent.apply { sum(reader) }
        #expect(outer.value == 1)
        #expect(visited(from: source.identifier, .searchOutputs) == [source, reader, outer].map(\.identifier))

        var result: [AnyAttribute] = []
        #expect(!source.identifier.breadthFirstSearch(options: .searchOutputs) {
            result.append($0)
            child.invalidate()
            return false
        })
        #expect(result == [source.identifier, outer.identifier])
        withExtendedLifetime(graph) {}
    }

    @Test
    func bodyMayDestroyTheSearchedSubgraph() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let source = subgraph.apply { Attribute(value: 1) }
        let reader = subgraph.apply { sum(source) }
        #expect(reader.value == 1)

        var result: [AnyAttribute] = []
        var readDuringSearch = 0
        #expect(!source.identifier.breadthFirstSearch(options: .searchOutputs) {
            result.append($0)
            subgraph.invalidate()
            // Still usable: nothing is destroyed until the search is over.
            readDuringSearch = source.value
            return false
        })
        #expect(result == [source.identifier])
        #expect(readDuringSearch == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func forgetsInputsThatAreNoLongerRead() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let first = Attribute(value: 1)
            let second = Attribute(value: 2)
            let useSecond = Attribute(value: 0)
            let reader = Attribute(SumRule { useSecond.wrappedValue == 0 ? [first] : [second] })
            #expect(reader.value == 1)
            #expect(visited(from: first.identifier, .searchOutputs) == [first.identifier, reader.identifier])

            useSecond.value = 1
            #expect(reader.value == 2)
            #expect(visited(from: first.identifier, .searchOutputs) == [first.identifier])
            #expect(visited(from: reader.identifier, .searchInputs) == [reader, second, useSecond].map(\.identifier))

            reader.identifier.addInput(first.identifier, token: 0)
            #expect(visited(from: first.identifier, .searchOutputs) == [first.identifier, reader.identifier])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func offsetAndIndirectAttributesStandForTheirSource() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let source = Attribute(value: (1, 2))
            let second = source.identifier.unsafeOffset(at: MemoryLayout<Int>.stride).unsafeCast(to: Int.self)
            let indirect = IndirectAttribute(source: second)
            let reader = sum(Attribute<Int>(identifier: indirect.identifier))
            #expect(reader.value == 2)

            let expected = [source.identifier, reader.identifier]
            #expect(visited(from: source.identifier, .searchOutputs) == expected)
            #expect(visited(from: second.identifier, .searchOutputs) == expected)
            #expect(visited(from: indirect.identifier, .searchOutputs) == expected)
            #expect(visited(from: reader.identifier, .searchInputs) == [reader.identifier, source.identifier])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func leavesTheGraphOnlyWhenAskedTo() {
        let graph = Graph()
        let otherGraph = Graph()
        let subgraph = Subgraph(graph: graph)
        let other = Subgraph(graph: otherGraph)
        let source = subgraph.apply { Attribute(value: 1) }
        let reader = other.apply { sum(source) }
        #expect(reader.value == 1)

        #expect(visited(from: source.identifier, .searchOutputs) == [source.identifier])
        #expect(
            visited(from: source.identifier, [.searchOutputs, .traverseGraphContexts]) ==
                [source.identifier, reader.identifier]
        )
        withExtendedLifetime((graph, otherGraph)) {}
    }
}
