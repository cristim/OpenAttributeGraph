//
//  Graph+Description.swift
//  OpenAttributeGraph

public import OpenAttributeGraphCxx

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension Graph {
    /// The attributes of the graph as a DOT digraph.
    public func graphvizDescription(includeValues: Bool) -> String {
        takeString(__OAGGraphCopyDotDescription(self, includeValues, 0))
    }

    public func print(includeValues: Bool) {
        Swift.print(graphvizDescription(includeValues: includeValues))
    }

    /// The rules being evaluated on this thread, the innermost first.
    public static func stackDescription(maxFrames: Int) -> String {
        takeString(__OAGGraphCopyStackDescription(maxFrames))
    }

    public static func printStack(maxFrames: Int) {
        Swift.print(stackDescription(maxFrames: maxFrames), terminator: "")
    }
}

private func takeString(_ text: UnsafeMutablePointer<CChar>) -> String {
    defer { free(text) }
    return String(cString: text)
}

// The descriptions free the result.
@_cdecl("OAGSwiftCopyValueDescription")
func OAGSwiftCopyValueDescription(_ type: UnsafeRawPointer, _ value: UnsafeRawPointer) -> UnsafeMutablePointer<CChar> {
    func describe<Value>(_: Value.Type) -> String {
        String(describing: value.assumingMemoryBound(to: Value.self).pointee)
    }
    let metadata = Metadata(rawValue: type.assumingMemoryBound(to: _Metadata.self))
    return strdup(_openExistential(metadata.type, do: describe))
}

// For the "self-type" of a "stack/frame" description, which casts it to a type again.
@_cdecl("OAGSwiftCopyTypeObject")
func OAGSwiftCopyTypeObject(_ type: UnsafeRawPointer) -> UnsafeMutableRawPointer {
    let metadata = Metadata(rawValue: type.assumingMemoryBound(to: _Metadata.self))
    return Unmanaged.passRetained(metadata.type as AnyObject).toOpaque()
}
