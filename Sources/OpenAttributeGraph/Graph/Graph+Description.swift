//
//  Graph+Description.swift
//  OpenAttributeGraph

import OpenAttributeGraphCxx

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The descriptions free the result.
@_cdecl("OAGSwiftCopyValueDescription")
func OAGSwiftCopyValueDescription(_ type: UnsafeRawPointer, _ value: UnsafeRawPointer) -> UnsafeMutablePointer<CChar> {
    func describe<Value>(_: Value.Type) -> String {
        String(describing: value.assumingMemoryBound(to: Value.self).pointee)
    }
    let metadata = Metadata(rawValue: type.assumingMemoryBound(to: _Metadata.self))
    return strdup(_openExistential(metadata.type, do: describe))
}
