//
//  TypeFieldsEnumDataTests.swift
//  OpenAttributeGraphShimsTests

import Testing

private struct Empty {}

private final class Object {}

private enum Multi: Equatable {
    case int(Int)
    case text(String)
    case nothing
}

/// Two references: the tag is in the spare bits of the pointer, which projection clears.
private enum Either {
    case left(Object)
    case right(Object)
}

private enum NoPayloads {
    case a, b
}

private indirect enum Tree: Equatable {
    case leaf(Int)
    case node(Tree, Tree)
    case end
}

private enum Chain {
    indirect case next(Int)
}

private enum EmptyPayloads {
    case void(Void)
    case plain
    case empty(Empty)
    case thin(Int.Type)
}

private struct Token: ~Copyable {
    var value = 0
}

private enum NoncopyableEnum: ~Copyable {
    case int(Int)
    case text(String)
    case token(Token)
}

// The signature of the declaration in OpenAttributeGraph: a different one for the same symbol crashes the compiler.
@_silgen_name("OAGTypeApplyEnumData")
private func applyEnumData(
    of type: Any.Type,
    value: UnsafeRawPointer,
    body: (Int, Any.Type, UnsafeRawPointer) -> Void
) -> Bool

private func metadata<T: ~Copyable>(of _: T.Type) -> UnsafeRawPointer {
    unsafeBitCast(T.self, to: UnsafeRawPointer.self)
}

/// The tag and payload of a value, or nil if the body is not called.
private func payload<T>(of value: T) -> String? {
    var value = value
    var found: String?
    let result = withUnsafeMutablePointer(to: &value) {
        withUnsafePointerToEnumCase(of: $0) { tag, type, pointer in
            func describe<P>(_: P.Type) -> String {
                "\(pointer.assumingMemoryBound(to: P.self).pointee)"
            }
            found = "\(tag) \(type) \(_openExistential(type, do: describe))"
        }
    }
    #expect(result == (found != nil))
    return found
}

@Suite
struct TypeFieldsEnumDataTests {
    @Test
    func cases() {
        var found: [String] = []
        let result = Metadata(EmptyPayloads.self).forEachField(options: .enumerateEnumCases) { name, offset, type in
            found.append("\(String(cString: name)): \(type) @\(offset)")
            return true
        }
        #expect(result)
        #expect(found == ["void: () @0", "empty: Empty @2", "thin: Int.Type @3"])
        #expect(!Metadata(NoPayloads.self).forEachField(options: .enumerateEnumCases) { _, _, _ in true })
    }

    /// The offset of a case is its tag: callers match it against the tag of a value.
    @Test
    func caseTags() {
        enum SinglePayload {
            case none
            case value(Object)
        }
        enum EmptyFirst {
            case first
            case second(Void)
            case third(Int)
            case fourth
            case fifth(String)
        }
        func check<T>(_ values: [(name: String, value: T)]) {
            var offsets: [String: Int] = [:]
            _ = Metadata(T.self).forEachField(options: .enumerateEnumCases) { name, offset, _ in
                offsets[String(cString: name)] = offset
                return true
            }
            #expect(offsets.count == values.count)
            for (name, value) in values {
                var value = value
                let tag = withUnsafeMutablePointer(to: &value) { Metadata(T.self).enumTag($0) }
                #expect(offsets[name] == Int(tag), "\(name)")
            }
        }
        check([("value", SinglePayload.value(Object()))])
        check([("int", Multi.int(1)), ("text", .text(""))])
        check([("second", EmptyFirst.second(())), ("third", .third(1)), ("fifth", .fifth(""))])
        check([("leaf", Tree.leaf(1)), ("node", .node(.end, .end))])
        check([("next", Chain.next(1))])
    }

    @Test
    func unknownCase() {
        let type = Metadata(unsafeBitCast(metadata(of: NoncopyableEnum.self), to: Any.Type.self))
        for (options, expected) in [
            (Metadata.ApplyOptions.enumerateEnumCases, false),
            ([.enumerateEnumCases, .continueAfterUnknownField], true),
        ] {
            var found: [String] = []
            let result = type.forEachField(options: options) { name, _, _ in
                found.append(String(cString: name))
                return true
            }
            #expect(result == expected)
            #expect(found == ["int", "text"])
        }
    }

    @Test
    func emptyPayloadsCompare() {
        enum Mixed {
            case int(Int)
            case text(String)
            case void(Void)
        }
        #expect(compareValues(Mixed.void(()), .void(()), mode: .bitwise))
        #expect(!compareValues(Mixed.void(()), .text(""), mode: .bitwise))
    }

    @Test
    func payloads() {
        #expect(payload(of: Multi.int(7)) == "0 Int 7")
        #expect(payload(of: Multi.text("seven")) == "1 String seven")
        #expect(payload(of: Multi.nothing) == nil)
        #expect(payload(of: Int?.some(3)) == "0 Int 3")
        #expect(payload(of: Int?.none) == nil)
        #expect(payload(of: Int??.some(nil)) == "0 Optional<Int> nil")
        #expect(payload(of: Result<Int, Never>.success(4)) == "0 Int 4")
        #expect(payload(of: 5) == nil)
    }

    @Test
    func emptyPayloads() {
        #expect(payload(of: EmptyPayloads.void(())) == "0 () ()")
        #expect(payload(of: EmptyPayloads.empty(Empty()))?.hasPrefix("2 Empty ") == true)
        #expect(payload(of: EmptyPayloads.plain) == nil)
        // A concrete metatype takes no bytes, so there is nothing to point to.
        #expect(payload(of: EmptyPayloads.thin(Int.self)) == nil)
    }

    @Test
    func indirectPayloads() {
        #expect(payload(of: Tree.leaf(2)) == "0 Int 2")
        #expect(payload(of: Tree.node(.leaf(1), .end))?.hasPrefix("1 (Tree, Tree) (") == true)
        #expect(payload(of: Tree.end) == nil)
        #expect(payload(of: Chain.next(6)) == "0 Int 6")
    }

    @Test
    func originalIsUnchanged() {
        for original in [Multi.int(7), .text(String(repeating: "x", count: 64)), .nothing] {
            var value = original
            var calls = 0
            withUnsafeMutablePointer(to: &value) { pointer in
                _ = withUnsafePointerToEnumCase(of: pointer) { _, _, _ in
                    calls += 1
                    // Also while the body runs.
                    #expect(pointer.pointee == original)
                }
            }
            #expect(calls == (original == .nothing ? 0 : 1))
            #expect(value == original)
        }

        let object = Object()
        var either = Either.right(object)
        var calls = 0
        withUnsafeMutablePointer(to: &either) { pointer in
            _ = withUnsafePointerToEnumCase(of: pointer) { tag, _, payload in
                calls += 1
                #expect(tag == 1)
                #expect(payload.load(as: Object.self) === object)
                guard case let .right(kept) = pointer.pointee else {
                    Issue.record()
                    return
                }
                #expect(kept === object)
            }
        }
        #expect(calls == 1)
    }

    @Test
    func payloadReferences() {
        final class Tracked {}
        enum Holder {
            case first(Tracked)
            case second(Tracked, Int)
        }
        weak var weakly: Tracked?
        do {
            let object = Tracked()
            weakly = object
            var value = Holder.second(object, 1)
            #expect(withUnsafeMutablePointer(to: &value) {
                withUnsafePointerToEnumCase(of: $0) { _, _, _ in }
            })
        }
        #expect(weakly == nil)
    }

    @Test
    func mutablePayloads() {
        var multi = Multi.int(1)
        #expect(withUnsafeMutablePointer(to: &multi) {
            withUnsafeMutablePointerToEnumCase(of: $0) { _, _, pointer in
                pointer.assumingMemoryBound(to: Int.self).pointee = 9
            }
        })
        #expect(multi == .int(9))

        var optional: String? = "a"
        withUnsafeMutablePointer(to: &optional) {
            _ = withUnsafeMutablePointerToEnumCase(of: $0) { _, _, pointer in
                pointer.assumingMemoryBound(to: String.self).pointee += "b"
            }
        }
        #expect(optional == "ab")

        let replacement = Object()
        var either = Either.right(Object())
        withUnsafeMutablePointer(to: &either) {
            _ = withUnsafeMutablePointerToEnumCase(of: $0) { _, _, pointer in
                pointer.assumingMemoryBound(to: Object.self).pointee = replacement
            }
        }
        guard case let .right(kept) = either else {
            Issue.record()
            return
        }
        #expect(kept === replacement)
    }

    @Test
    func mutableIndirectPayloadKeepsCopies() {
        var tree = Tree.node(.leaf(1), .leaf(2))
        let copy = tree
        withUnsafeMutablePointer(to: &tree) {
            _ = withUnsafeMutablePointerToEnumCase(of: $0) { _, _, pointer in
                pointer.assumingMemoryBound(to: (Tree, Tree).self).pointee.0 = .end
            }
        }
        #expect(tree == .node(.end, .leaf(2)))
        #expect(copy == .node(.leaf(1), .leaf(2)))

        var chain = Chain.next(1)
        let chainCopy = chain
        withUnsafeMutablePointer(to: &chain) {
            _ = withUnsafeMutablePointerToEnumCase(of: $0) { _, _, pointer in
                pointer.assumingMemoryBound(to: Int.self).pointee = 2
            }
        }
        #expect(payload(of: chain) == "0 Int 2")
        #expect(payload(of: chainCopy) == "0 Int 1")
    }

    @Test
    func noncopyableEnum() {
        let value = UnsafeMutablePointer<NoncopyableEnum>.allocate(capacity: 1)
        defer { value.deallocate() }
        let type = unsafeBitCast(metadata(of: NoncopyableEnum.self), to: Any.Type.self)

        value.initialize(to: .text("kept"))
        var text: String?
        var address: UnsafeRawPointer?
        #expect(applyEnumData(of: type, value: value) { _, _, pointer in
            address = pointer
            text = pointer.assumingMemoryBound(to: String.self).pointee
        })
        #expect(text == "kept")
        // Projected in place: a noncopyable value is not copied.
        #expect(address == UnsafeRawPointer(value))
        switch value.move() {
        case let .text(kept): #expect(kept == "kept")
        default: Issue.record()
        }

        // The type of a noncopyable payload is not told.
        value.initialize(to: .token(Token()))
        #expect(!applyEnumData(of: type, value: value) { _, _, _ in Issue.record() })
        value.deinitialize(count: 1)
    }
}
