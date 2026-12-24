//
//  Graph.swift
//  OpenAttributeGraph
//
//  Audited for 3.2.1
//  Status: WIP

public import OpenAttributeGraphCxx

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// The importer's conformances belong to no module: these give the library its own, which clients of the framework link.
extension Graph: @retroactive Equatable {
    public static func == (lhs: Graph, rhs: Graph) -> Bool {
        lhs === rhs
    }
}

extension Graph {
    public static func typeIndex(
        ctx: GraphContext,
        body: _AttributeBody.Type,
        valueType: Metadata,
        flags: _AttributeType.Flags,
        update: AttributeUpdateBlock
    ) -> Int {
        let box = GraphRuleType(
            body: body,
            valueType: valueType.rawValue,
            flags: flags,
            update: update()
        )
        return box.retainedIndex()
    }
}

private final class GraphRuleType {
    let body: _AttributeBody.Type
    let valueType: UnsafePointer<_Metadata>
    // The rule's type flags: `.mainThread` rules are evaluated through the graph's main thread handler.
    let flags: _AttributeType.Flags
    let update: (UnsafeMutableRawPointer, AnyAttribute) -> Void

    init(
        body: _AttributeBody.Type,
        valueType: UnsafePointer<_Metadata>,
        flags: _AttributeType.Flags,
        update: @escaping (UnsafeMutableRawPointer, AnyAttribute) -> Void
    ) {
        self.body = body
        self.valueType = valueType
        self.flags = flags
        self.update = update
    }

    // Swift metadata pointers are aligned; bit zero identifies a retained rule type.
    func retainedIndex() -> Int {
        Int(bitPattern: Unmanaged.passRetained(self).toOpaque()) | 1
    }
}

private let internLock: UnsafeMutablePointer<pthread_mutex_t> = {
    let lock = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    pthread_mutex_init(lock, nil)
    return lock
}()
private var internedTypes: [GraphRuleType] = []
private var internedIndices: [UnsafeRawPointer: Int] = [:]

// An interned type is named by its position, which survives truncation to 32 bits, with bits zero and one set. A
// retained rule type has bit one clear, as its pointer is aligned.
private func isInterned(_ index: Int) -> Bool {
    index & 3 == 3
}

/// The C function `OAGGraphInternAttributeType`. An interned type lives as long as the process.
@_silgen_name("OAGGraphInternAttributeType")
public func _internAttributeType(
    _: GraphContext,
    _ body: Metadata,
    _ make: () -> UnsafePointer<_AttributeType>
) -> Int {
    let key = UnsafeRawPointer(body.rawValue)
    pthread_mutex_lock(internLock)
    let known = internedIndices[key]
    pthread_mutex_unlock(internLock)
    if let known { return known }
    guard let bodyType = body.type as? _AttributeBody.Type else {
        preconditionFailure("\(body.type) is no attribute body")
    }
    // Not under the lock: `make` may intern other types.
    let type = make()
    let update = type.pointee.update
    let ruleType = GraphRuleType(
        body: bodyType,
        valueType: type.pointee.value_id.rawValue,
        flags: type.pointee.flags
    ) { body, attribute in
        callUpdateClosure(update.thunk, update.context, body, attribute)
    }
    pthread_mutex_lock(internLock)
    defer { pthread_mutex_unlock(internLock) }
    if let first = internedIndices[key] { return first }
    retainClosureContext(update.context)
    let index = internedTypes.count << 2 | 3
    internedTypes.append(ruleType)
    internedIndices[key] = index
    return index
}

@_silgen_name("OAGSwiftRetainClosureContext")
private func retainClosureContext(_ context: UnsafeRawPointer?)

@_silgen_name("OAGSwiftCallUpdateClosure")
private func callUpdateClosure(
    _ thunk: UnsafeRawPointer,
    _ context: UnsafeRawPointer?,
    _ body: UnsafeMutableRawPointer,
    _ attribute: AnyAttribute
)

/// The C function `OAGGraphWithMainThreadHandler`.
@_silgen_name("OAGGraphWithMainThreadHandler")
public func _withMainThreadHandler(_ graph: Graph, _ body: () -> Void, _ handler: (() -> Void) -> Void) {
    graph.withMainThreadHandler(handler, do: body)
}

private func graphRuleType(_ index: Int) -> GraphRuleType {
    if isInterned(index) {
        pthread_mutex_lock(internLock)
        defer { pthread_mutex_unlock(internLock) }
        return internedTypes[index >> 2]
    }
    return Unmanaged<GraphRuleType>.fromOpaque(UnsafeRawPointer(bitPattern: index & ~1)!).takeUnretainedValue()
}

// Each attribute holds a reference to its rule type, so the one `typeIndex` returns can be given up after creating.
@_cdecl("OAGSwiftRetainRuleType")
func OAGSwiftRetainRuleType(_ index: Int) {
    guard !isInterned(index) else { return }
    _ = Unmanaged.passUnretained(graphRuleType(index)).retain()
}

@_cdecl("OAGSwiftReleaseRuleType")
func OAGSwiftReleaseRuleType(_ index: Int) {
    guard !isInterned(index) else { return }
    Unmanaged.passUnretained(graphRuleType(index)).release()
}

#if OPENATTRIBUTEGRAPH_TEST_HOOKS
@_silgen_name("swift_retainCount")
private func swiftRetainCount(_ object: UnsafeMutableRawPointer) -> Int

@_cdecl("OAGRuleTypeRetainCountForTesting")
func OAGRuleTypeRetainCountForTesting(_ index: Int) -> Int {
    swiftRetainCount(Unmanaged.passUnretained(graphRuleType(index)).toOpaque())
}
#endif

@_cdecl("OAGSwiftRuleValueMetadata")
func OAGSwiftRuleValueMetadata(_ index: Int) -> UnsafeRawPointer {
    UnsafeRawPointer(graphRuleType(index).valueType)
}

@_cdecl("OAGSwiftRuleBodyMetadata")
func OAGSwiftRuleBodyMetadata(_ index: Int) -> UnsafeRawPointer {
    UnsafeRawPointer(Metadata(graphRuleType(index).body).rawValue)
}

@_cdecl("OAGSwiftRuleFlags")
func OAGSwiftRuleFlags(_ index: Int) -> UInt32 {
    graphRuleType(index).flags.rawValue
}

@_cdecl("OAGSwiftUpdateRule")
func OAGSwiftUpdateRule(_ index: Int, _ body: UnsafeMutableRawPointer, _ attribute: UInt32) {
    let rule = graphRuleType(index)
    let attribute = AnyAttribute(rawValue: attribute)
    guard rule.flags.contains(.mainThread),
          let handler = MainThreadHandler.current,
          handler.graph === attribute.graph else {
        rule.update(body, attribute)
        return
    }
    // The handler decides where the closure runs, possibly on another thread. The closure must see the same
    // graph update and the same updating attribute as the rule would have seen here.
    let update = Graph.clearUpdate()
    handler.run {
        let outerUpdate = Graph.clearUpdate()
        Graph.setUpdate(update)
        var subgraph = Subgraph.current.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
        var runningRule = attribute
        let outerAttribute = OAGGraphExchangeUpdatingAttribute(attribute, &subgraph, &runningRule)
        defer {
            _ = OAGGraphExchangeUpdatingAttribute(outerAttribute, &subgraph, &runningRule)
            Graph.setUpdate(outerUpdate)
        }
        rule.update(body, attribute)
    }
}

@_cdecl("OAGSwiftDestroyBody")
func OAGSwiftDestroyBody(_ index: Int, _ body: UnsafeMutableRawPointer) {
    let type = graphRuleType(index).body
    if type._hasDestroySelf {
        type._destroySelf(body)
    }
}

@_cdecl("OAGSwiftMainThreadHandlerGraph")
func OAGSwiftMainThreadHandlerGraph() -> UnsafeRawPointer? {
    MainThreadHandler.current.map { UnsafeRawPointer(Unmanaged.passUnretained($0.graph).toOpaque()) }
}

// Only called when the handler graph above is not nil.
@_cdecl("OAGSwiftRunOnMainThread")
func OAGSwiftRunOnMainThread(_ function: @convention(c) (UnsafeRawPointer) -> Void, _ context: UnsafeRawPointer) {
    MainThreadHandler.current!.run { function(context) }
}

/// The handler installed by `Graph.withMainThreadHandler(_:do:)` on the current thread.
private final class MainThreadHandler {
    let graph: Graph
    let run: (() -> Void) -> Void

    init(graph: Graph, run: @escaping (() -> Void) -> Void) {
        self.graph = graph
        self.run = run
    }

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    static var current: MainThreadHandler? {
        get {
            pthread_getspecific(key).map { Unmanaged<MainThreadHandler>.fromOpaque($0).takeUnretainedValue() }
        }
        set {
            pthread_setspecific(key, newValue.map { Unmanaged.passUnretained($0).toOpaque() })
        }
    }
}

@_silgen_name("OAGGraphExchangeUpdatingAttribute")
private func OAGGraphExchangeUpdatingAttribute(
    _ attribute: AnyAttribute,
    _ subgraph: inout UnsafeRawPointer?,
    _ rule: inout AnyAttribute
) -> AnyAttribute

@_silgen_name("OAGGraphSetInvalidationCallback")
private func OAGGraphSetInvalidationCallback(
    graph: Graph,
    _ callback: @escaping (AnyAttribute) -> Void
)

@_silgen_name("OAGGraphSetUpdateCallback")
private func OAGGraphSetUpdateCallback(
    graph: Graph,
    _ callback: @escaping () -> Void
)

extension Graph {
    public static func withoutUpdate<V>(_ body: () -> V) -> V {
        let update = clearUpdate()
        defer { setUpdate(update) }
        return body()
    }

    public func withoutSubgraphInvalidation<V>(_ body: () -> V) -> V {
        let wasDeferring = beginDeferringSubgraphInvalidation()
        defer { endDeferringSubgraphInvalidation(wasDeferring: wasDeferring) }
        return body()
    }

    /// Runs `body` with `deadline` set on the graph, for rules that ask to be cancelled once it has passed.
    public func withDeadline<V>(
        _ deadline: UInt64,
        _ body: () -> V
    ) -> V {
        let previous = __OAGGraphGetDeadline(self)
        __OAGGraphSetDeadline(self, deadline)
        defer { __OAGGraphSetDeadline(self, previous) }
        return body()
    }

    public func onInvalidation(_ callback: @escaping (AnyAttribute) -> Void) {
        OAGGraphSetInvalidationCallback(graph: self, callback)
    }

    public func onUpdate(_ callback: @escaping () -> Void) {
        OAGGraphSetUpdateCallback(graph: self, callback)
    }

    /// Runs `body` with `handler` installed on the current thread.
    ///
    /// While it is installed, every rule of this graph that is flagged `.mainThread` and evaluated on this thread
    /// is passed to `handler` as a closure instead of being run directly. The handler runs the closure (typically
    /// on the main thread, and before it returns). The `destroy()` and deinitializers of this graph's invalidated
    /// attributes are passed to it the same way.
    public func withMainThreadHandler(_ handler: (() -> Void) -> Void, do body: () -> Void) {
        withoutActuallyEscaping(handler) { handler in
            let installed = MainThreadHandler(graph: self, run: handler)
            let previous = MainThreadHandler.current
            MainThreadHandler.current = installed
            defer { MainThreadHandler.current = previous }
            withExtendedLifetime(installed) { body() }
        }
    }
}

extension Graph {
    @_transparent
    public func startProfiling() {
        __OAGGraphStartProfiling(self)
    }

    @_transparent
    public func stopProfiling() {
        __OAGGraphStopProfiling(self)
    }

    @_transparent
    public func resetProfile() {
        __OAGGraphResetProfile(self)
    }

    public static func startProfiling() {
        __OAGGraphStartProfiling(nil)
    }

    public static func stopProfiling() {
        __OAGGraphStopProfiling(nil)
    }

    public static func resetProfile() {
        __OAGGraphResetProfile(nil)
    }
}

extension Graph {
    @_transparent
    public var mainUpdates: Int { numericCast(counter(for: .mainThreadUpdates)) }
}

extension Graph {
    // NOTE: Currently Swift does not support generic computed variable
    @_silgen_name("OAGGraphGetOutputValue")
    @inline(__always)
    @inlinable
    public static func outputValue<Value>() -> UnsafePointer<Value>?

    @_silgen_name("OAGGraphSetOutputValue")
    @inline(__always)
    @inlinable
    public static func setOutputValue<Value>(_ value: UnsafePointer<Value>)
}

extension Graph {
    @_transparent
    public static func anyInputsChanged(excluding excludedInputs: [AnyAttribute]) -> Bool {
        return __OAGGraphAnyInputsChanged(excludedInputs, excludedInputs.count)
    }
}

#if canImport(Darwin)
import Foundation
#endif

extension Graph {
    public func archiveJSON(name: String?) {
        // Darling's Foundation overlay has no JSONSerialization and no NSDictionary bridging.
        #if canImport(Darwin) && !OPENATTRIBUTEGRAPH_DARLING
        let options: NSDictionary = [
            DescriptionOption.format: "graph/dict",
            DescriptionOption.includeValues: true,
        ]
        guard let description = Graph.description(self, options: options) as? [String: Any] else {
            return
        }
        var name = name ?? "graph"
        name.append(".ag-json")
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent(name)
        guard let data = try? JSONSerialization.data(withJSONObject: description, options: []) else {
            return
        }
        let url = URL(fileURLWithPath: path)
        do {
            try data.write(to: url, options: [])
            Swift.print("Wrote graph data to \"\(path)\".")
        } catch {}
        #endif
    }
}
