//
//  CompareValuesLayoutTests.swift
//  OpenAttributeGraphShimsTests

import Dispatch
import Testing

private final class Box {
    var value: Int
    init(_ value: Int = 0) { self.value = value }
}

/// Equal whatever it holds.
private struct Lenient: Equatable {
    var value: Int
    static func == (_: Self, _: Self) -> Bool { true }
}

private final class NeverEqual: Equatable {
    static func == (_: NeverEqual, _: NeverEqual) -> Bool { false }
}

private struct Padded {
    var small: UInt8
    var large: Int64
}

private protocol Marker {}
extension Int: Marker {}
private struct Large: Marker {
    var a, b, c, d: Int
}

private indirect enum Tree {
    case leaf(Int)
    case node(Tree, Tree)
}

private enum Choice {
    case box(Box)
    case padded(Padded)
    case text(String)
    case lenient(Lenient)
    case first
    case second
}

private let modes: [ComparisonMode] = [.bitwise, .indirect, .equatableUnlessPOD, .equatableAlways]

/// Compares the bytes of two `Padded` shaped buffers that differ only in their padding.
private func comparePadding<T>(as _: T.Type, mode: ComparisonMode, large: (Int64, Int64) = (2, 2)) -> Bool {
    let size = MemoryLayout<T>.stride
    let buffers = [(UInt8(0xAA), large.0), (UInt8(0x55), large.1)].map { garbage, large in
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        buffer.initializeMemory(as: UInt8.self, repeating: garbage, count: size)
        // Zero is the tag of `some` and of the `padded` case when they need one after the payload.
        if size > 16 { buffer.storeBytes(of: 0, toByteOffset: 16, as: UInt8.self) }
        buffer.storeBytes(of: 1, toByteOffset: 0, as: UInt8.self)
        buffer.storeBytes(of: large, toByteOffset: 8, as: Int64.self)
        return buffer
    }
    defer { buffers.forEach { $0.deallocate() } }
    return __OAGCompareValues(buffers[0], buffers[1], Metadata(T.self), ComparisonOptions(mode: mode))
}

struct CompareValuesLayoutTests {
    @Test(arguments: modes)
    func paddingIsNotCompared(mode: ComparisonMode) {
        struct Nested { var inner: Padded }
        #expect(comparePadding(as: Padded.self, mode: mode))
        #expect(comparePadding(as: Nested.self, mode: mode))
        #expect(comparePadding(as: (UInt8, Int64).self, mode: mode))
        #expect(comparePadding(as: Padded?.self, mode: mode))
        #expect(!comparePadding(as: Padded.self, mode: mode, large: (2, 3)))
        #expect(!comparePadding(as: Padded?.self, mode: mode, large: (2, 3)))
    }

    @Test
    func modeAppliesToNestedFields() {
        struct Inner { var lenient: Lenient; var other: Int }
        struct Outer { var inner: Inner; var pair: (Lenient, Int) }
        let a = Outer(inner: Inner(lenient: Lenient(value: 1), other: 1), pair: (Lenient(value: 1), 1))
        let b = Outer(inner: Inner(lenient: Lenient(value: 2), other: 1), pair: (Lenient(value: 2), 1))
        var c = b
        c.inner.other = 2
        #expect(!compareValues(a, b, mode: .bitwise))
        #expect(!compareValues(a, b, mode: .equatableUnlessPOD))
        #expect(compareValues(a, b, mode: .equatableAlways))
        #expect(!compareValues(a, c, mode: .equatableAlways))
    }

    @Test
    func enums() {
        let box = Box()
        let same: [(Choice, Choice)] = [
            (.box(box), .box(box)),
            (.text("a string too long to be stored inline"), .text(["a string too long", "to be stored inline"].joined(separator: " "))),
            (.lenient(Lenient(value: 1)), .lenient(Lenient(value: 2))),
            (.first, .first),
        ]
        for (a, b) in same {
            #expect(compareValues(a, b))
        }
        let different: [(Choice, Choice)] = [
            (.box(box), .box(Box())),
            (.text("a"), .text("b")),
            (.first, .second),
            (.first, .box(box)),
            (.text("a"), .lenient(Lenient(value: 1))),
        ]
        for (a, b) in different {
            #expect(!compareValues(a, b))
        }
        #expect(!compareValues(Choice.lenient(Lenient(value: 1)), .lenient(Lenient(value: 2)), mode: .bitwise))
    }

    @Test
    func enumsDoNotKeepOrLoseReferences() {
        weak var released: Box?
        do {
            let box = Box(7)
            released = box
            let value = Choice.box(box)
            for _ in 0 ..< 100 {
                #expect(compareValues(value, value))
            }
            #expect(box.value == 7)
        }
        #expect(released == nil)
    }

    @Test
    func indirectEnums() {
        func tree(_ last: Int) -> Tree { .node(.leaf(1), .node(.leaf(2), .leaf(last))) }
        #expect(compareValues(tree(3), tree(3)))
        #expect(!compareValues(tree(3), tree(4)))
        #expect(!compareValues(tree(3), .leaf(1)))
        #expect(compareValues(tree(3), tree(3), mode: .indirect))
        #expect(!compareValues(tree(3), tree(3), mode: .bitwise))
        let shared = tree(3)
        #expect(compareValues(shared, shared, mode: .bitwise))

        enum Single { case value(Int), none; indirect case boxed(Int) }
        #expect(compareValues(Single.boxed(1), .boxed(1)))
        #expect(!compareValues(Single.boxed(1), .boxed(2)))
        #expect(!compareValues(Single.boxed(1), .value(1)))
    }

    @Test
    func optionalsAndClasses() {
        let box = Box()
        #expect(compareValues(box, box))
        #expect(!compareValues(box, Box()))
        #expect(compareValues(box as Box?, box))
        #expect(!compareValues(box as Box?, Box()))
        #expect(!compareValues(box as Box?, nil))
        #expect(compareValues(Box?.none, nil))
    }

    @Test
    func arrays() {
        struct Plain { var value: Int }
        #expect(compareValues([1, 2], [1, 2]))
        #expect(!compareValues([1, 2], [1, 3]))
        #expect(!compareValues([1, 2], [1, 2], mode: .bitwise))
        let plain = [Plain(value: 1)]
        #expect(compareValues(plain, plain))
        #expect(!compareValues(plain, [Plain(value: 1)]))
    }

    @Test
    func closures() {
        struct Holder { var body: () -> Int }
        func make(_ value: Int) -> Holder { Holder(body: { value }) }
        let holder = make(1)
        #expect(compareValues(holder, holder))
        #expect(!compareValues(holder, make(2)))
    }

    @Test
    func existentialsAndMetatypes() {
        #expect(compareValues(1 as Any, 1 as Any))
        #expect(!compareValues(1 as Any, 2 as Any))
        #expect(!compareValues(1 as Any, UInt(1) as Any))
        #expect(!compareValues(1 as Any, "1" as Any))
        // Held in separate boxes.
        #expect(compareValues(Large(a: 1, b: 2, c: 3, d: 4) as any Marker, Large(a: 1, b: 2, c: 3, d: 4)))
        #expect(!compareValues(Large(a: 1, b: 2, c: 3, d: 4) as any Marker, Large(a: 1, b: 2, c: 3, d: 5)))
        #expect(!compareValues(1 as any Marker, Large(a: 1, b: 2, c: 3, d: 4)))
        let box = Box()
        #expect(compareValues(box as AnyObject, box))
        #expect(!compareValues(box as AnyObject, Box()))
        #expect(compareValues(box as Any, box))
        #expect(compareValues(Int.self as Any.Type, Int.self))
        #expect(!compareValues(Int.self as Any.Type, String.self))
    }

    @Test
    func genericEmptyAndReferenceStorage() {
        struct Generic<T> { var first: T; var second: Int }
        #expect(compareValues(Generic(first: Lenient(value: 1), second: 1), Generic(first: Lenient(value: 2), second: 1)))
        #expect(!compareValues(Generic(first: "a", second: 1), Generic(first: "b", second: 1)))
        #expect(!compareValues(Generic(first: 1, second: 1), Generic(first: 1, second: 2)))

        struct Empty {}
        #expect(compareValues(Empty(), Empty()))
        #expect(compareValues((), ()))

        struct Weak { weak var box: Box?; var other: Int }
        struct Unowned { unowned var box: Box }
        let box = Box()
        let other = Box()
        #expect(compareValues(Weak(box: box, other: 1), Weak(box: box, other: 1)))
        #expect(!compareValues(Weak(box: box, other: 1), Weak(box: other, other: 1)))
        #expect(!compareValues(Weak(box: box, other: 1), Weak(box: nil, other: 1)))
        #expect(compareValues(Unowned(box: box), Unowned(box: box)))
        #expect(!compareValues(Unowned(box: box), Unowned(box: other)))
        // The referent's `==` is not called through weak storage: the same reference is the same value.
        struct WeakEquatable { weak var object: NeverEqual? }
        let never = NeverEqual()
        #expect(compareValues(WeakEquatable(object: never), WeakEquatable(object: never)))
    }

    @Test
    func overrideAppliesToNestedType() {
        struct Target: Equatable {
            var value: Int
            static func == (_: Self, _: Self) -> Bool { true }
        }
        struct Wrapper { var target: Target; var other: Int }
        func setMode(_ mode: ComparisonMode) {
            let descriptor = Metadata(Target.self).nominalDescriptor!
            __OAGOverrideComparisonForTypeDescriptor(UnsafeMutableRawPointer(mutating: descriptor), mode)
        }
        let a = Wrapper(target: Target(value: 1), other: 1)
        let b = Wrapper(target: Target(value: 2), other: 1)
        #expect(!compareValues(a, b, mode: .bitwise))
        setMode(.equatableAlways)
        #expect(compareValues(a, b, mode: .bitwise))
        #expect(!compareValues(a, Wrapper(target: a.target, other: 2), mode: .bitwise))
        setMode(.bitwise)
        #expect(!compareValues(a, b, mode: .equatableAlways))
        #expect(!compareValues(a.target, b.target, mode: .equatableAlways))
    }

    @Test
    func concurrentFirstUse() {
        struct Leaf { var text: String; var lenient: Lenient }
        struct Root { var leaves: (Leaf, Leaf?); var tree: Tree; var any: Any }
        let leaf = Leaf(text: "a", lenient: Lenient(value: 1))
        let value = Root(leaves: (leaf, leaf), tree: .node(.leaf(1), .leaf(2)), any: leaf)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for mode in modes.dropFirst() {
                #expect(compareValues(value, value, mode: mode))
            }
        }
    }

    @Test
    func overriddenEqualityDecidesInEveryModeAndInsideOtherValues() {
        struct Target { var value: Int }
        struct Wrapper { var target: Target; var other: Int }
        let descriptor = Metadata(Target.self).nominalDescriptor!
        let a = Wrapper(target: Target(value: 1), other: 1)
        let b = Wrapper(target: Target(value: 3), other: 1)
        #expect(!compareValues(a, b, mode: .bitwise))
        __OAGOverrideEqualityForTypeDescriptor(descriptor, { lhs, rhs, _ in
            lhs.load(as: Int.self) % 2 == rhs.load(as: Int.self) % 2
        }, nil)
        #expect(compareValues(a, b, mode: .bitwise))
        #expect(compareValues(a.target, b.target))
        #expect(!compareValues(a.target, Target(value: 2), mode: .bitwise))
        __OAGOverrideEqualityForTypeDescriptor(descriptor, nil, nil)
        #expect(!compareValues(a, b, mode: .bitwise))
    }
}
