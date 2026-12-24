//
//  External.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: Complete

@frozen
public struct External<Value> {
    public init() {}
}

// MARK: - _AttributeBody

extension External: _AttributeBody {
    public static var comparisonMode: ComparisonMode { .equatableAlways }

    public static var flags: Flags { [] }

    public static func _update(_: UnsafeMutableRawPointer, attribute _: AnyAttribute) {}
}

// MARK: CustomStringConvertible

extension External: CustomStringConvertible {
    public var description: String { Metadata(Value.self).description }
}

// MARK: - _External

/// The body type of an external attribute that does not name its value type.
public struct _External: _AttributeBody, CustomStringConvertible {
    public static var comparisonMode: ComparisonMode { .equatableAlways }

    public static var flags: Flags { [] }

    // GUESS: the text.
    public var description: String { "External" }
}
