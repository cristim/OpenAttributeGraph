//
//  TreeElementTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

private func values(of element: TreeElement) -> [String] {
    element.values.map { value in value.key.map { String(cString: $0) } ?? "" }
}

private func addValue(_ attribute: Attribute<Int>, _ key: String, flags: UInt32 = 0) {
    // The key is copied: the pointer does not outlive the call.
    key.withCString { Subgraph.addTreeValue(attribute, forKey: $0, flags: flags) }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct TreeElementTests {
    init() {
        Subgraph.setShouldRecordTree()
    }

    @Test
    func recordsElementsValuesAndNodes() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let (outer, inner, node) = subgraph.apply { () -> (Attribute<Int>, Attribute<Int>, Attribute<Int>) in
            let outer = Attribute(value: 1)
            let inner = Attribute(value: 2)
            Subgraph.beginTreeElement(value: outer, flags: 0)
            addValue(outer, "first", flags: 3)
            Subgraph.beginTreeElement(value: inner, flags: 1)
            let node = Attribute(value: 3)
            Subgraph.endTreeElement(value: inner)
            addValue(inner, "second")
            Subgraph.endTreeElement(value: outer)
            return (outer, inner, node)
        }

        let root = try #require(subgraph.treeRoot)
        #expect(root.value == outer.identifier)
        #expect(root.type == Metadata(Int.self))
        #expect(root.flags == 0)
        #expect(root.parent == nil)
        #expect(values(of: root) == ["first", "second"])
        let first = try #require(root.values.map { $0 }.first)
        #expect(first.value == outer.identifier)
        #expect(first.flags == 3)
        #expect(first.type == Metadata(Int.self))

        let children = root.children.map { $0 }
        #expect(children.map(\.value) == [inner.identifier])
        #expect(children.first?.flags == 1)
        #expect(children.first?.parent == root)
        #expect(root.localChildren.map { $0 } == children)
        #expect(children.first?.nodes.map { $0 } == [node.identifier])
        #expect(root.nodes.map { $0 } == [])
        withExtendedLifetime(graph) {}
    }

    @Test
    func forgetsTheElementsOfInvalidatedSubgraphsWhenAViewIsRebuilt() throws {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let owner = parent.apply { Attribute(value: 0) }
        parent.apply {
            Subgraph.beginTreeElement(value: owner, flags: 0)
            Subgraph.endTreeElement(value: owner)
        }
        let root = try #require(parent.treeRoot)

        var previous: TreeElement?
        for number in 0 ..< 3 {
            let child = Subgraph(graph: graph)
            parent.addChild(child)
            child.setTreeOwner(owner.identifier)
            let view = child.apply { () -> Attribute<Int> in
                let view = Attribute(value: number)
                Subgraph.beginTreeElement(value: view, flags: 0)
                addValue(view, "state")
                Subgraph.endTreeElement(value: view)
                return view
            }
            let element = try #require(child.treeRoot)
            #expect(element.parent == root)
            #expect(root.children.map { $0 } == [element])
            // The owner's element is in another subgraph: not a local child of it.
            #expect(root.localChildren.map { $0 } == [])
            #expect(element.value == view.identifier)
            #expect(element != previous)

            child.invalidate()
            #expect(root.children.map { $0 } == [])
            #expect(element.value == nil)
            #expect(element.parent == nil)
            #expect(values(of: element) == [])
            #expect(child.treeRoot == nil)
            previous = element
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func forgetsDestroyedAttributes() throws {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let owner = parent.apply { Attribute(value: 0) }
        let value = child.apply { Attribute(value: 1) }
        var node: Attribute<Int>?
        parent.apply {
            Subgraph.beginTreeElement(value: owner, flags: 0)
            addValue(value, "gone")
            addValue(owner, "kept")
            node = child.apply { Attribute(value: 2) }
            Subgraph.beginTreeElement(value: value, flags: 0)
            Subgraph.beginTreeElement(value: owner, flags: 1)
            Subgraph.endTreeElement(value: owner)
            Subgraph.endTreeElement(value: value)
            Subgraph.endTreeElement(value: owner)
        }
        let root = try #require(parent.treeRoot)
        #expect(values(of: root) == ["gone", "kept"])
        let middle = try #require(root.children.map { $0 }.first)
        #expect(middle.value == value.identifier)
        #expect(node != nil)

        // Destroys the attributes of the child, while the elements belong to the parent.
        child.invalidate()
        #expect(values(of: root) == ["kept"])
        #expect(middle.value == nil)
        #expect(root.children.map(\.value) == [owner.identifier])
        #expect(root.nodes.map { $0 } == [])
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOwnerSetLaterTakesTheElementsUnlessItIsBelowThem() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        let other = Subgraph(graph: graph)
        let (top, inner) = subgraph.apply { (Attribute(value: 1), Attribute(value: 2)) }
        subgraph.apply {
            Subgraph.beginTreeElement(value: top, flags: 0)
            other.apply {
                Subgraph.beginTreeElement(value: inner, flags: 0)
                Subgraph.endTreeElement(value: inner)
            }
            Subgraph.endTreeElement(value: top)
        }
        let root = try #require(subgraph.treeRoot)
        // Its own child: following the parents would never end.
        subgraph.setTreeOwner(inner.identifier)
        #expect(root.parent == nil)

        let owner = other.apply { Attribute(value: 3) }
        other.apply {
            Subgraph.beginTreeElement(value: owner, flags: 0)
            Subgraph.endTreeElement(value: owner)
        }
        subgraph.setTreeOwner(owner.identifier)
        #expect(root.parent?.value == owner.identifier)
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOwnerMayBeCreatedInsideAnElement() throws {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let owner = parent.apply { () -> Attribute<Int> in
            let view = Attribute(value: 1)
            Subgraph.beginTreeElement(value: view, flags: 0)
            defer { Subgraph.endTreeElement(value: view) }
            return Attribute(value: 2)
        }
        child.setTreeOwner(owner.identifier)
        child.apply {
            let view = Attribute(value: 3)
            Subgraph.beginTreeElement(value: view, flags: 0)
            Subgraph.endTreeElement(value: view)
        }
        let root = try #require(parent.treeRoot)
        #expect(try #require(child.treeRoot).parent == root)
        withExtendedLifetime(graph) {}
    }

    @Test
    func endingAnElementEndsTheOnesInsideIt() throws {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply {
            let outer = Attribute(value: 1)
            let inner = Attribute(value: 2)
            Subgraph.beginTreeElement(value: outer, flags: 0)
            Subgraph.beginTreeElement(value: inner, flags: 0)
            Subgraph.endTreeElement(value: outer)
            addValue(outer, "outside")
        }
        let root = try #require(subgraph.treeRoot)
        #expect(values(of: root) == [])
        #expect(root.children.flatMap { values(of: $0) } == [])
        withExtendedLifetime(graph) {}
    }

    @Test
    func aValueOfAnElementThatIsGoneIsDropped() throws {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let (outer, inner) = parent.apply { (Attribute(value: 1), Attribute(value: 2)) }
        parent.apply {
            Subgraph.beginTreeElement(value: outer, flags: 0)
            child.apply { Subgraph.beginTreeElement(value: inner, flags: 0) }
            child.invalidate()
            addValue(inner, "inner")
            Subgraph.endTreeElement(value: inner)
            addValue(outer, "outer")
            Subgraph.endTreeElement(value: outer)
        }
        #expect(values(of: try #require(parent.treeRoot)) == ["outer"])
        withExtendedLifetime(graph) {}
    }
}
