//
//  CompareValuesStorageTests.swift
//  OpenAttributeGraphShimsTests

import Dispatch
#if canImport(Glibc)
import Glibc
#endif
import Testing

/// Compares two values held in buffers whose bytes around them differ.
private func compareInDirtyBuffers<T>(_ lhs: T, _ rhs: T, mode: ComparisonMode = .equatableAlways) -> Bool {
    let size = MemoryLayout<T>.stride + 64
    let buffers = [(lhs, UInt8(0xAA)), (rhs, UInt8(0x55))].map { value, garbage in
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        buffer.initializeMemory(as: UInt8.self, repeating: garbage, count: size)
        buffer.bindMemory(to: T.self, capacity: 1).initialize(to: value)
        return buffer
    }
    defer {
        for buffer in buffers {
            buffer.assumingMemoryBound(to: T.self).deinitialize(count: 1)
            buffer.deallocate()
        }
    }
    return __OAGCompareValues(buffers[0], buffers[1], Metadata(T.self), ComparisonOptions(mode: mode))
}

private struct NonCopyable: ~Copyable {
    var value: Int
}

private struct NonCopyableHolder: ~Copyable {
    var held: NonCopyable
    var other: UInt8 = 1
}

private enum NonCopyableChoice: ~Copyable {
    case first(NonCopyable)
    case second(String)
}

private struct GenericHolder<T>: ~Copyable {
    var value: T
    var held: NonCopyable
}

private struct CountedHolder<T>: ~Copyable {
    var value: T
    var held: Int
    let counter: Counter
    deinit { counter.deinits += 1 }
}

/// Generic, so that the metadata of the holder is made at run time.
@inline(never)
private func compareCountedResults<T>(_ value: T, held lhs: Int, _ rhs: Int, counter: Counter) -> Bool {
    compareNonCopyable(
        Result<CountedHolder<T>, any Error>.success(CountedHolder(value: value, held: lhs, counter: counter)),
        .success(CountedHolder(value: value, held: rhs, counter: counter))
    )
}

private struct LenientValue: Equatable {
    var value: Int
    static func == (_: Self, _: Self) -> Bool { true }
}

#if os(Linux)
private struct PackHolder<each T> {
    var values: (repeat each T)
}
#endif

private func compareNonCopyable<T: ~Copyable>(_ lhs: consuming T, _ rhs: consuming T) -> Bool {
    let type: any (~Copyable).Type = T.self
    let buffers = UnsafeMutablePointer<T>.allocate(capacity: 2)
    buffers.initialize(to: lhs)
    (buffers + 1).initialize(to: rhs)
    defer {
        buffers.deinitialize(count: 2)
        buffers.deallocate()
    }
    return __OAGCompareValues(
        buffers, buffers + 1,
        Metadata(unsafeBitCast(type, to: Any.Type.self)),
        ComparisonOptions(mode: .equatableAlways)
    )
}

@MainActor
private struct MainOnly: @MainActor Equatable {
    nonisolated(unsafe) var value: Int

    nonisolated init(_ value: Int) { self.value = value }

    static func == (_: Self, _: Self) -> Bool {
        MainActor.preconditionIsolated()
        return true
    }
}

private final class Counter {
    var deinits = 0
}

private final class Tracked {
    let counter: Counter
    init(_ counter: Counter) { self.counter = counter }
    deinit { counter.deinits += 1 }
}

/// The boxes of the second case have the case in their spare bits, so they are only valid after projection.
private enum Held {
    indirect case first(Tracked)
    indirect case second(Tracked, Int)
}

struct CompareValuesStorageTests {
    @Test
    func metatypeFields() {
        struct Trailing { var x: Int; var type: Int.Type }
        struct Alone { var type: Int.Type }
        struct InTuple { var pair: (Int.Type, String) }
        struct InOptional { var type: Int.Type?; var x: Int8 }
        #expect(compareInDirtyBuffers(Trailing(x: 1, type: Int.self), Trailing(x: 1, type: Int.self)))
        #expect(!compareInDirtyBuffers(Trailing(x: 1, type: Int.self), Trailing(x: 2, type: Int.self)))
        #expect(compareInDirtyBuffers(Alone(type: Int.self), Alone(type: Int.self)))
        #expect(compareInDirtyBuffers(InTuple(pair: (Int.self, "a")), InTuple(pair: (Int.self, "a"))))
        #expect(!compareInDirtyBuffers(InTuple(pair: (Int.self, "a")), InTuple(pair: (Int.self, "b"))))
        #expect(compareInDirtyBuffers(InOptional(type: Int.self, x: 1), InOptional(type: Int.self, x: 1)))
        #expect(!compareInDirtyBuffers(InOptional(type: Int.self, x: 1), InOptional(type: nil, x: 1)))
    }

    @Test
    func metatypeEnumPayload() {
        // `wide` makes the enum larger than the metadata of the `typed` payload.
        enum Choice { case typed(Int.Type, String), wide(String, String), number(Int) }
        let value = Choice.typed(Int.self, String(repeating: "long string ", count: 5))
        #expect(compareValues(value, value))
        #expect(!compareValues(value, .typed(Int.self, "b")))
        #expect(!compareValues(value, .number(1)))

        // Read as its metadata says, the string would be taken from the wrong bytes.
        struct InOptionalTuple { var pair: (Int.Type, String)?; var x: Int }
        let text = String(repeating: "long string ", count: 5)
        #expect(compareValues(InOptionalTuple(pair: (Int.self, text), x: 1), InOptionalTuple(pair: (Int.self, text), x: 1)))
        #expect(!compareValues(InOptionalTuple(pair: (Int.self, text), x: 1), InOptionalTuple(pair: (Int.self, "b"), x: 1)))

        // Read with the offsets of the payload tuple, most of the first Int64 would be skipped as padding.
        enum Skewed { case typed(Int.Type, UInt8, Int64, Int64), wide(Int, Int, Int, Int) }
        #expect(!compareValues(Skewed.typed(Int.self, 1, 0, 0), .typed(Int.self, 1, 256, 0)))
    }

    @Test
    func nonCopyableTypes() {
        // Not inside `#expect`, which requires Copyable arguments.
        let results = [
            compareNonCopyable(NonCopyableHolder(held: NonCopyable(value: 1)), NonCopyableHolder(held: NonCopyable(value: 1))),
            compareNonCopyable(NonCopyableHolder(held: NonCopyable(value: 1)), NonCopyableHolder(held: NonCopyable(value: 2))),
            compareNonCopyable(NonCopyableChoice.first(NonCopyable(value: 1)), .first(NonCopyable(value: 1))),
            compareNonCopyable(NonCopyableChoice.first(NonCopyable(value: 1)), .first(NonCopyable(value: 2))),
        ]
        #expect(results == [true, false, true, false])
    }

    /// Metadata made at run time for these says it is copyable.
    @Test
    func genericNonCopyableTypes() {
        let results = [
            compareNonCopyable(
                GenericHolder(value: 1, held: NonCopyable(value: 1)), GenericHolder(value: 1, held: NonCopyable(value: 1))
            ),
            compareNonCopyable(
                GenericHolder(value: 1, held: NonCopyable(value: 1)), GenericHolder(value: 1, held: NonCopyable(value: 2))
            ),
            compareNonCopyable(
                Result<NonCopyable, any Error>.success(NonCopyable(value: 1)), .success(NonCopyable(value: 1))
            ),
            compareNonCopyable(
                Result<NonCopyable, any Error>.success(NonCopyable(value: 1)), .success(NonCopyable(value: 2))
            ),
        ]
        #expect(results == [true, false, true, false])
    }

    /// Types that are not copyable because of an argument, or whose arguments are not read.
    @Test
    func nonCopyableArguments() {
        let counter = Counter()
        let results = [
            compareCountedResults(1, held: 1, 1, counter: counter), compareCountedResults(1, held: 1, 2, counter: counter),
        ]
        #expect(results == [true, false])
        #expect(counter.deinits == 4)
        #if os(Linux)
        // The unused words of an existential are not set, so only a difference is certain.
        let existential = compareNonCopyable(
            Result<any ~Copyable, any Error>.success(NonCopyable(value: 1)), .success(NonCopyable(value: 2))
        )
        #expect(!existential)
        let arrays = [
            compareNonCopyable(
                InlineArray<2, NonCopyable> { NonCopyable(value: $0) }, InlineArray<2, NonCopyable> { NonCopyable(value: $0) }
            ),
            compareNonCopyable(
                InlineArray<2, NonCopyable> { NonCopyable(value: $0) }, InlineArray<2, NonCopyable> { NonCopyable(value: $0 + 1) }
            ),
        ]
        #expect(arrays == [true, false])
        #endif
    }

    /// Copyable generics are still read field by field, so the nested lenient `==` applies.
    @Test
    func genericCopyableTypes() {
        let lhs = LenientValue(value: 1)
        let rhs = LenientValue(value: 2)
        #expect(compareValues(Result<LenientValue, any Error>.success(lhs), .success(rhs)))
        #expect(compareValues(Result<LenientValue?, any Error>.success(lhs), .success(rhs)))
        #expect(!compareValues(Result<Int, any Error>.success(1), .success(2)))
        #expect(compareValues(Int??.some(1), .some(1)))
        #expect(compareValues([["a"]], [["a"]]))
        #if os(Linux)
        #expect(compareValues(PackHolder(values: (lhs, 1)), PackHolder(values: (rhs, 1))))
        #expect(compareValues(
            Result<PackHolder<LenientValue>, any Error>.success(PackHolder(values: lhs)),
            .success(PackHolder(values: rhs))
        ))
        #endif
    }

    @Test
    func overrideModeAboveTheLast() {
        struct Target: Equatable {
            var value: Int
            static func == (_: Self, _: Self) -> Bool { true }
        }
        let descriptor = Metadata(Target.self).__nominalDescriptor!
        __OAGOverrideComparisonForTypeDescriptor(
            UnsafeMutableRawPointer(mutating: descriptor), ComparisonMode(rawValue: 9)!
        )
        #expect(compareValues(Target(value: 1), Target(value: 2), mode: .bitwise))
    }

    /// `==` is true for unequal values, so a false result means the bytes were compared.
    @Test
    @MainActor
    func isolatedConformance() {
        // The runtime knows isolated conformances since Swift 6.2.
        guard #available(macOS 26, iOS 26, tvOS 26, watchOS 26, visionOS 26, *) else { return }
        let values = (MainOnly(1), MainOnly(2))
        let arrays = ([values.0], [values.1])
        func offMain() -> [Bool] {
            nonisolated(unsafe) var results: [Bool] = []
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                results = [compareValues(values.0, values.1), compareValues(arrays.0, arrays.1)]
                done.signal()
            }
            done.wait()
            return results
        }
        #expect(offMain() == [false, false])
        #expect(compareValues(values.0, values.1))
        #expect(compareValues(arrays.0, arrays.1))
        #expect(offMain() == [false, false])
    }

    @Test
    func indirectBoxesOfMultiPayloadEnum() {
        let counter = Counter()
        do {
            let object = Tracked(counter)
            let value = Held.second(object, 1)
            for _ in 0 ..< 100 {
                #expect(compareValues(value, .second(object, 1)))
            }
            #expect(!compareValues(value, .second(object, 2)))
            #expect(!compareValues(value, .first(object)))
        }
        #expect(counter.deinits == 1)
    }

    #if canImport(Glibc)
    /// The reflection records of an imported C struct leave out its bitfields.
    @Test
    func importedBitfields() {
        struct Holder { var info: tcp_info; var other: Int }
        let lhs = Holder(info: tcp_info(), other: 1)
        var rhs = lhs
        #expect(compareValues(lhs, rhs))
        rhs.info.tcpi_snd_wscale = 3
        #expect(!compareValues(lhs, rhs))
    }
    #endif
}
