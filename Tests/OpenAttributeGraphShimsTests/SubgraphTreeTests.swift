//
//  SubgraphTreeTests.swift
//  OpenAttributeGraphShimsTests
//
//  Copyright (C) 2026 Lubos Dolezel

import OpenAttributeGraphShims
import Testing

private let marked = AnyAttribute.Flags(rawValue: 1 << 2)

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SubgraphTreeTests {
    @Test
    func keepsTheIndex() {
        let graph = Graph()
        let first = Subgraph(graph: graph)
        let second = Subgraph(graph: graph)
        #expect(first.index == 0)
        first.index = 7
        #expect(first.index == 7)
        #expect(second.index == 0)
        withExtendedLifetime(graph) {}
    }

    @Test
    func intersectsFlagsOfTheSubgraphsBelow() {
        let graph = Graph()
        let parent = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let sibling = Subgraph(graph: graph)
        parent.addChild(child)
        parent.addChild(sibling)
        let attribute = child.apply { Attribute(value: 1) }
        attribute.flags = marked
        #expect(parent.intersects(flags: marked))
        #expect(child.intersects(flags: [marked, AnyAttribute.Flags(rawValue: 1)]))
        #expect(!child.intersects(flags: AnyAttribute.Flags(rawValue: 1)))
        #expect(!sibling.intersects(flags: marked))

        child.invalidate()
        #expect(!parent.intersects(flags: marked))
        withExtendedLifetime(graph) {}
    }

    @Test
    func movesToAnotherParent() {
        let graph = Graph()
        let old = Subgraph(graph: graph)
        let new = Subgraph(graph: graph)
        let child = Subgraph(graph: graph)
        let grandchild = Subgraph(graph: graph)
        old.addChild(child, tag: 3)
        child.addChild(grandchild)

        child.move(to: new)
        #expect(old.childCount == 0)
        #expect(new.childCount == 1)
        var tag: UInt8 = 0
        #expect(new.child(at: 0, tag: &tag) === child)
        #expect(tag == 3)
        #expect(child.parentCount == 1)
        #expect(new.isAncestor(of: grandchild))

        // Below itself: refused.
        child.move(to: grandchild)
        #expect(child.parentCount == 1)
        #expect(!grandchild.isAncestor(of: child))

        child.move(to: nil)
        #expect(new.childCount == 0)
        #expect(child.parentCount == 0)
        #expect(child.childCount == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func movingLeavesEveryOldParentAndRefusesAnInvalidOne() {
        let graph = Graph()
        let parents = (0 ..< 3).map { _ in Subgraph(graph: graph) }
        let child = Subgraph(graph: graph)
        parents[0].addChild(child)
        parents[1].addChild(child)
        child.move(to: parents[2])
        #expect(parents.map(\.childCount) == [0, 0, 1])

        parents[0].invalidate()
        child.move(to: parents[0])
        #expect(parents[2].childCount == 1)
        withExtendedLifetime(graph) {}
    }

    @Test
    func refusesAnAncestorAsChild() {
        let graph = Graph()
        let top = Subgraph(graph: graph)
        let middle = Subgraph(graph: graph)
        let bottom = Subgraph(graph: graph)
        top.addChild(middle)
        middle.addChild(bottom)

        bottom.addChild(top)
        middle.addChild(top, tag: 1)
        top.addChild(top)
        #expect(bottom.childCount == 0)
        #expect(middle.childCount == 1)
        #expect(top.childCount == 1)
        #expect(top.parentCount == 0)
        withExtendedLifetime(graph) {}
    }
}
