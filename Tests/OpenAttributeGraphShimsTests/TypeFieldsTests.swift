//
//  TypeFieldsTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import Testing

private struct Empty {}

private struct ZeroSized {
    var void: Void
    var empty: Empty
    var int: Int
    var thin: Int.Type
    var thick: Any.Type
}

private struct Wrapped<Value> {
    struct Nested<Other> {
        var value: Value
        var other: Other
    }

    var nested: Nested<[Value]>
}

private final class References {
    weak var weakly: References?
    unowned var unownedly: References
    lazy var later = 1

    init(_ other: References) {
        unownedly = other
    }
}

private class Base<Value> {
    var first: Value
    init(_ first: Value) { self.first = first }
}

private class Derived<Other>: Base<String> {
    var other: Other
    init(other: Other) {
        self.other = other
        super.init("")
    }
}

private final class Leaf: Derived<[Int8]> {
    var last: Double = 0
}

private final class FromFoundation: NSObject {
    var value = 1
}

private struct Token: ~Copyable {
    var value = 0
}

private final class HoldsToken {
    var before = 1
    var token = Token()
    var after = 2
}

private struct NoncopyableStruct: ~Copyable {
    var before = 1
    var token = Token()
    var void: Void = ()
}

private struct Ünit {
    struct Inner {}
}

private protocol P {}
private protocol Q {}
protocol Primary<Element> { associatedtype Element }
enum MySelf { enum Inner { struct Deep {} } }

/// The metadata of a type, also of a noncopyable one, which has no `Any.Type`.
private func metadata<T: ~Copyable>(of _: T.Type) -> UnsafeRawPointer {
    unsafeBitCast(T.self, to: UnsafeRawPointer.self)
}

private func fields(
    of type: Any.Type,
    options: Metadata.ApplyOptions = [],
    stopAt: String? = nil
) -> (Bool, [String]) {
    var found: [String] = []
    let result = Metadata(type).forEachField(options: options) { name, offset, fieldType in
        found.append("\(String(cString: name)): \(fieldType) @\(offset)")
        return String(cString: name) != stopAt
    }
    return (result, found)
}

@Suite
struct TypeFieldsTests {
    @Test
    func emptyAndZeroSizedFields() {
        #expect(fields(of: Empty.self) == (true, []))
        #expect(fields(of: Void.self) == (true, []))
        #expect(fields(of: Empty.self, options: .enumerateClassFields) == (false, []))
        #expect(fields(of: (Int, Int).self, options: .enumerateEnumCases) == (false, []))
        #expect(fields(of: ZeroSized.self) == (true, [
            "void: () @0", "empty: Empty @0", "int: Int @0", "thin: Int.Type @0", "thick: Any.Type @8",
        ]))
    }

    @Test
    func genericAndNestedTypes() {
        #expect(fields(of: Wrapped<Int>.self) == (true, ["nested: Nested<Array<Int>> @0"]))
        #expect(fields(of: Wrapped<Int>.Nested<String>.self) == (true, ["value: Int @0", "other: String @8"]))
    }

    @Test
    func tupleLabels() {
        #expect(fields(of: (a: Int8, Int, b: Bool).self) == (true, ["a: Int8 @0", ".1: Int @8", "b: Bool @16"]))
    }

    @Test
    func otherKinds() {
        let options: [Metadata.ApplyOptions] = [[], .enumerateClassFields, .enumerateEnumCases]
        for type: Any.Type in [(() -> Void).self, (any P).self, Int.Type.self] {
            for option in options {
                #expect(fields(of: type, options: option) == (false, []))
            }
        }
    }

    @Test
    func namesOutliveTheWalk() {
        struct Kept {
            var a = 1
            var aFieldNameThatIsLongerThanAnInlineStringBuffer = 2
        }
        func names(of type: Any.Type) -> [UnsafePointer<Int8>] {
            var found: [UnsafePointer<Int8>] = []
            _ = Metadata(type).forEachField(options: []) { name, _, _ in
                found.append(name)
                return true
            }
            return found
        }
        let tuple = (aTupleLabelThatIsLongerThanAnInlineStringBuffer: 1, 2).self
        let ofStruct = names(of: Kept.self)
        let ofTuple = names(of: type(of: tuple))
        for other: Any.Type in [ZeroSized.self, (b: Int, anotherLabelOfAboutTheSameLengthAsTheFirstOne: Int).self] {
            _ = names(of: other)
        }
        #expect(ofStruct.map { String(cString: $0) } == ["a", "aFieldNameThatIsLongerThanAnInlineStringBuffer"])
        #expect(ofTuple.map { String(cString: $0) } == ["aTupleLabelThatIsLongerThanAnInlineStringBuffer", ".1"])
        // One copy of a label, not one per walk.
        #expect(names(of: type(of: tuple)) == ofTuple)
    }

    @Test
    func classFields() {
        #expect(fields(of: References.self, options: .enumerateClassFields) == (true, [
            "weakly: Optional<References> @16", "unownedly: References @24",
            "$__lazy_storage_$_later: Optional<Int> @32",
        ]))
        #expect(fields(of: References.self) == (false, []))
    }

    @Test
    func inheritedFieldsComeFirst() {
        #expect(fields(of: Leaf.self, options: .enumerateClassFields) == (true, [
            "first: String @16", "other: Array<Int8> @32", "last: Double @40",
        ]))
        #expect(fields(of: FromFoundation.self, options: .enumerateClassFields).1.last?.hasPrefix("value: Int @")
            == true)
    }

    #if canImport(ObjectiveC)
    @Test
    func objectiveCClass() {
        #expect(fields(of: NSString.self, options: .enumerateClassFields) == (false, []))
    }
    #endif

    @Test
    func bodyStops() {
        #expect(fields(of: Leaf.self, options: .enumerateClassFields, stopAt: "other") == (false, [
            "first: String @16", "other: Array<Int8> @32",
        ]))
    }

    @Test
    func unknownField() {
        #expect(fields(of: HoldsToken.self, options: .enumerateClassFields) == (false, ["before: Int @16"]))
        #expect(fields(of: HoldsToken.self, options: [.enumerateClassFields, .continueAfterUnknownField]) == (true, [
            "before: Int @16", "after: Int @32",
        ]))
    }

    @Test
    func noncopyableType() {
        let type = Metadata(rawValue: metadata(of: NoncopyableStruct.self).assumingMemoryBound(to: _Metadata.self))
        var found: [String] = []
        let result = type.forEachField(options: .continueAfterUnknownField) { name, _, fieldType in
            found.append("\(String(cString: name)): \(fieldType)")
            return true
        }
        #expect(result)
        #expect(found == ["before: Int", "void: ()"])
    }

    @Test
    func globalForEachFieldStopsAtUnknownField() {
        var names: [String] = []
        forEachField(of: unsafeBitCast(metadata(of: NoncopyableStruct.self), to: Any.Type.self)) { name, _, _ in
            names.append(String(cString: name))
        }
        #expect(names == ["before"])
    }

    @Test
    func descriptions() {
        struct Local {}

        #expect(Metadata(Local.self).description == "TypeFieldsTests.Local")
        #expect(Metadata(Empty.self).description == "Empty")
        #expect(Metadata(Ünit.Inner.self).description == "Ünit.Inner")
        #expect(Metadata(Wrapped<Int>.Nested<[String: Empty]>.self).description
            == "Wrapped<Int>.Nested<Dictionary<String, Empty>>")
        #expect(Metadata((Int, x: Empty?).self).description == "(Int, x: Optional<Empty>)")
        #expect(Metadata(((inout Int) throws -> [Empty]).self).description == "(inout Int) throws -> Array<Empty>")
        #expect(Metadata((any P & Q).self).description == "P & Q")
        #expect(Metadata(Any.self).description == "Any")
        #expect(Metadata((any Primary<Int>).self).description == "any Primary<Self.Primary.Element == Int>")
        #expect(Metadata(MySelf.Inner.Deep.self).description == "MySelf.Inner.Deep")
        #expect(Metadata(Int.Type.self).description == "Int.Type")
        #expect(Metadata(Int.InExtension.self).description == "Int.InExtension")
        func variadic(_: Int...) {}
        #expect(Metadata(type(of: variadic)).description == "(Int...) -> ()")
    }

    @Test
    func descriptionIsNotLeaked() {
        weak var description: NSString?
        do {
            let returned = unsafeBitCast(__OAGTypeDescription(Metadata(Int.self)), to: NSString.self)
            description = returned
            #expect(description == "Int")
        }
        #expect(description == nil)
    }

    #if OPENATTRIBUTEGRAPH_SUPPORT_2024_API
    @Test
    func signatures() {
        func local() -> Any.Type {
            struct Same { var a = 0 }
            return Same.self
        }
        func otherLocal() -> Any.Type {
            struct Same { var a = 0 }
            return Same.self
        }
        #expect(Metadata(local()).signature == Metadata(local()).signature)
        #expect(Metadata(local()).signature != Metadata(otherLocal()).signature)
        #expect(Metadata([Int].self).signature != Metadata([Int8].self).signature)
        // The scheme covers the name, size, stride, alignment and fields.
        var bytes = Metadata((Int8, Int).self).signature.bytes
        #expect(withUnsafeBytes(of: &bytes) { $0.map { String($0, radix: 16) }.joined(separator: " ") }
            == "ae 68 2b 9d 3e ad 45 5d f 7d 8d d0 7e c3 a4 d3 40 e3 bc 80")
    }
    #endif
}

extension Int {
    fileprivate struct InExtension {}
}
