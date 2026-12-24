//
//  OAGTypeApplyEnumData.swift
//
//
//

@_silgen_name("OAGTypeApplyEnumData")
private func OAGTypeApplyEnumData(
    of type: Any.Type,
    value: UnsafeRawPointer,
    body: (Int, Any.Type, UnsafeRawPointer) -> Void
) -> Bool

@_silgen_name("OAGTypeApplyMutableEnumData")
private func OAGTypeApplyMutableEnumData(
    of type: Any.Type,
    value: UnsafeMutableRawPointer,
    body: (Int, Any.Type, UnsafeMutableRawPointer) -> Void
) -> Bool

/// Calls `body` with the tag, payload type and payload of an enum value.
///
/// Returns false, without calling `body`, if `T` is not an enum or the case of the value has no readable payload.
@discardableResult
public func withUnsafePointerToEnumCase<T>(
    of value: UnsafeMutablePointer<T>,
    do body: (Int, Any.Type, UnsafeRawPointer) -> Void
) -> Bool {
    OAGTypeApplyEnumData(of: T.self, value: value, body: body)
}

/// Like ``withUnsafePointerToEnumCase(of:do:)``, and what `body` writes to the payload stays in the value.
@discardableResult
public func withUnsafeMutablePointerToEnumCase<T>(
    of value: UnsafeMutablePointer<T>,
    do body: (Int, Any.Type, UnsafeMutableRawPointer) -> Void
) -> Bool {
    OAGTypeApplyMutableEnumData(of: T.self, value: value, body: body)
}
