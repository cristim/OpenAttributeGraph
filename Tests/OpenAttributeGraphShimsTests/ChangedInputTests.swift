//
//  ChangedInputTests.swift
//  OpenAttributeGraphShimsTests

import Foundation
import OpenAttributeGraphShims
import Testing

private final class Log {
    var changes: [[Bool]] = []
    var runs = 0
}

private struct TwoReadsRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([$source.changedValue().changed, $source.changedValue().changed])
        value = source + other.value
    }
}

private struct NestedReadRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let inner: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        let first = $source.changedValue().changed
        _ = inner.value
        log.changes.append([first, $source.changedValue().changed])
        value = source
    }
}

private struct SignalRule: StatefulRule {
    typealias Value = Int

    let signal: Attribute<Void>
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([signal.changedValue().changed])
        value = other.value
    }
}

private struct MainThreadRule: StatefulRule {
    typealias Value = Int

    static var flags: Flags { .mainThread }

    let source: Attribute<Int>
    let other: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.changes.append([source.changedValue().changed, source.changedValue().changed])
        value = other.value
    }
}

/// An external attribute that produces its own value.
private struct CountingBody: _AttributeBody {
    let log: Log

    static func _update(_ body: UnsafeMutableRawPointer, attribute _: AnyAttribute) {
        let log = body.assumingMemoryBound(to: CountingBody.self).pointee.log
        log.runs += 1
        withUnsafePointer(to: log.runs) { Graph.setOutputValue($0) }
    }
}

// The thread drops its reference before withoutActuallyEscaping checks that none is left.
private func runOnAnotherThread(_ run: () -> Void) {
    withoutActuallyEscaping(run) { run in
        var body: (() -> Void)? = run
        let finished = DispatchSemaphore(value: 0)
        Thread {
            body?()
            body = nil
            finished.signal()
        }.start()
        finished.wait()
    }
}

private struct DoubleRule: Rule {
    typealias Value = Int

    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ChangedInputTests {
    private func withSubgraph(_ body: () -> Void) {
        withGraph { _, _ in body() }
    }

    private func withGraph(_ body: (Graph, Subgraph) -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        subgraph.apply { body(graph, subgraph) }
    }

    @Test
    func everyReadInOneUpdateSaysTheSame() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let other = Attribute(value: 0)
            let rule = Attribute(TwoReadsRule(source: source, other: other, log: log))
            _ = rule.value
            source.value = 2
            _ = rule.value
            other.value = 1
            _ = rule.value
            #expect(log.changes == [[true, true], [true, true], [false, false]])
        }
    }

    @Test
    func anotherRuleRunInBetweenDoesNotChangeTheAnswer() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let inner = Attribute(DoubleRule(source: source))
            let rule = Attribute(NestedReadRule(source: source, inner: inner, log: log))
            _ = rule.value
            source.value = 2
            _ = rule.value
            #expect(log.changes == [[true, true], [true, true]])
        }
    }

    @Test
    func invalidatedSignalCountsAsChangedOnce() {
        withSubgraph {
            let log = Log()
            let signal = Attribute(value: ())
            let other = Attribute(value: 0)
            let rule = Attribute(SignalRule(signal: signal, other: other, log: log))
            _ = rule.value
            other.value = 1
            _ = rule.value
            signal.invalidateValue()
            _ = rule.value
            other.value = 2
            _ = rule.value
            #expect(log.changes == [[true], [false], [true], [false]])
        }
    }

    @Test
    func invalidatedExternalAttributeKeepsItsValue() {
        withSubgraph {
            let source = Attribute(value: 7)
            source.invalidateValue()
            #expect(source.identifier.hasValue)
            #expect(source.value == 7)
        }
    }

    @Test
    func readsOnAnotherThreadCountForTheSameUpdate() {
        withGraph { graph, _ in
            let log = Log()
            let source = Attribute(value: 1)
            let other = Attribute(value: 1)
            let rule = Attribute(MainThreadRule(source: source, other: other, log: log))
            func update() {
                graph.withMainThreadHandler(runOnAnotherThread) { _ = rule.value }
            }
            update()
            other.value = 2
            update()
            source.value = 2
            update()
            #expect(log.changes == [[true, true], [false, false], [true, true]])
        }
    }

    @Test
    func invalidatedExternalAttributeRunsItsBodyAgain() {
        withSubgraph {
            let log = Log()
            let attribute: Attribute<Int> = withUnsafePointer(to: CountingBody(log: log)) { body in
                Attribute(body: body, value: nil, flags: .external) { CountingBody._update }
            }
            #expect(attribute.value == 1)
            attribute.invalidateValue()
            #expect(attribute.value == 2)
        }
    }

    @Test
    func mutatingAnExternalBodyKeepsTheValueAndCountsAsChanged() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 7)
            let rule = Attribute(TwoReadsRule(source: source, other: Attribute(value: 0), log: log))
            _ = rule.value
            source.mutateBody(as: External<Int>.self, invalidating: true) { _ in }
            #expect(rule.value == 7)
            #expect(log.changes.last == [true, true])
        }
    }
}
