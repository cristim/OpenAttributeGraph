//
//  TreeElement.swift
//  OpenAttributeGraph
//
//  Copyright (C) 2026 Lubos Dolezel

public import OpenAttributeGraphCxx

extension TreeElement {
    /// The attribute the element was begun with, while the element is recorded.
    public var value: AnyAttribute? {
        let value = _value
        return value == .nil ? nil : value
    }

    /// The children recorded in the same subgraph as the element.
    public var localChildren: LocalChildren {
        LocalChildren(base: children)
    }

    public struct LocalChildren: Sequence, IteratorProtocol {
        public var base: TreeElementChildIterator

        @_alwaysEmitIntoClient
        public mutating func next() -> TreeElement? {
            base._nextLocal()
        }
    }
}

extension TreeElementChildIterator: @retroactive Sequence, @retroactive IteratorProtocol {}

extension TreeElementValueIterator: @retroactive Sequence, @retroactive IteratorProtocol {}

extension TreeElementNodeIterator: @retroactive Sequence, @retroactive IteratorProtocol {
    public mutating func next() -> AnyAttribute? {
        let node = _next()
        return node == .nil ? nil : node
    }
}
