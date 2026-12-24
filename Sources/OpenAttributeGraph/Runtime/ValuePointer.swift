//
//  ValuePointer.swift
//  OpenAttributeGraph

/// `withUnsafePointer(to:_:)` for the values and bodies given to the graph, which takes a null pointer as "none". The
/// address that `withUnsafePointer` gives for a type without data, such as `Void`, is arbitrary and can be null.
func withValuePointer<Value, Result>(to value: Value, _ body: (UnsafePointer<Value>) -> Result) -> Result {
    guard MemoryLayout<Value>.size == 0 else {
        return withUnsafePointer(to: value, body)
    }
    return body(UnsafePointer(bitPattern: MemoryLayout<Value>.alignment)!)
}
