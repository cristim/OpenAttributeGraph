//
//  UpdateCancellationTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
    var cancels = true
    var told: [Bool] = []
    var changed: [Bool] = []
    var cancelled: [Bool] = []
    var modified: [Bool] = []
    var passed: [Bool] = []
}

/// Reads its source, then gives up while `log.cancels`, before or after it stores.
private struct CancellingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log
    var onlyPastDeadline = false

    mutating func updateValue() {
        log.runs += 1
        log.passed.append(__OAGGraphHasDeadlinePassed())
        log.told.append(updateWasCancelled)
        log.modified.append(AnyAttribute.currentWasModified)
        let (read, changed) = source.changedValue()
        log.changed.append(changed)
        if log.cancels {
            if onlyPastDeadline {
                log.cancelled.append(__OAGGraphCancelUpdateIfNeeded())
            } else {
                __OAGGraphCancelUpdate()
                log.cancelled.append(updateWasCancelled)
            }
        }
        value = read
    }
}

private struct ReadingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.runs += 1
        let (read, changed) = source.changedValue()
        log.changed.append(changed)
        value = read
    }
}

private struct SkippingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>

    mutating func updateValue() {
        if !hasValue || Graph.anyInputsChanged(excluding: []) {
            value = source.value
        }
    }
}

/// Reads its source and stores twice, whether or not that read cancelled it.
private struct RelayingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        _ = source.value
        log.cancelled.append(__OAGGraphCancelUpdateIfNeeded())
        log.told.append(updateWasCancelled)
        value = 10
        value = 11
    }
}

private final class Cycle {
    var reader: Attribute<Int>?
    var reads = true
}

/// Reads its source only while `cycle.reads`.
private struct SometimesReadingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let trigger: Attribute<Int>
    let cycle: Cycle

    mutating func updateValue() {
        if cycle.reads {
            _ = source.value
        }
        value = trigger.value
    }
}

/// Evaluates its own reader, then gives up while `log.cancels`, before it stores.
private struct EvaluatingRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let cycle: Cycle
    let log: Log

    mutating func updateValue() {
        let read = source.value
        _ = cycle.reader?.value
        if log.cancels {
            __OAGGraphCancelUpdate()
        }
        value = read
    }
}

/// Reads through an indirect attribute, and while `log.cancels` moves that to another source and gives up.
private struct SwitchingRule: StatefulRule {
    typealias Value = Int

    let trigger: Attribute<Int>
    let indirect: IndirectAttribute<Int>
    let replacement: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        _ = trigger.value
        let (read, changed) = indirect.projectedValue.changedValue()
        log.changed.append(changed)
        if log.cancels {
            indirect.source = replacement
            __OAGGraphCancelUpdate()
        }
        value = read
    }
}

private struct SignalledRule: StatefulRule {
    typealias Value = Int

    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.modified.append(AnyAttribute.currentWasModified)
        value = source.value
    }
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct UpdateCancellationTests {
    @Test
    func cancelledRuleKeepsItsValueAndLosesNoChange() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let outerLog = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                let outer = Attribute(ReadingRule(source: rule, log: outerLog))
                #expect(outer.value == 1)

                log.cancels = true
                input = 2
                #expect(outer.value == 1)
                #expect(log.cancelled == [true])
                #expect(rule.valueState.contains(.dirty))
                #expect(outer.valueState.contains(.dirty))

                log.cancels = false
                #expect(outer.value == 2)
                #expect(log.told == [false, false, true])
                #expect(log.changed == [true, true, true])
                #expect(outerLog.changed == [true, false, true])
                #expect(!rule.valueState.contains(.dirty))

                input = 3
                #expect(outer.value == 3)
                #expect(log.told.last == false)
            }
        }
    }

    @Test
    func readerThatAsksForChangedInputsLosesNoChange() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                let skipping = Attribute(SkippingRule(source: rule))
                #expect(skipping.value == 1)

                log.cancels = true
                input = 2
                #expect(skipping.value == 1)

                log.cancels = false
                #expect(skipping.value == 2)
            }
        }
    }

    @Test
    func ruleWithoutValueRunsToItsEnd() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let log = Log()
                let rule = Attribute(CancellingRule(source: Attribute(value: 1), log: log))
                #expect(rule.value == 1)
                #expect(log.cancelled == [false])
                #expect(!rule.valueState.contains(.dirty))
            }
        }
    }

    @Test
    func cancelsOnlyPastTheDeadline() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let rule = Attribute(CancellingRule(source: $input, log: log, onlyPastDeadline: true))
                #expect(rule.value == 1)

                input = 2
                let early = graph.withDeadline(.max) { rule.value }
                #expect(early == 2)

                input = 3
                let late = graph.withDeadline(0) {
                    #expect(!__OAGGraphHasDeadlinePassed())
                    return rule.value
                }
                #expect(late == 2)
                #expect(__OAGGraphGetDeadline(graph) == .max)
                #expect(log.passed == [false, false, true])
                #expect(log.cancelled == [false, false, true])
            }
        }
    }

    @Test
    func subgraphUpdateStopsAtACancellation() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                rule.flags = AnyAttribute.Flags(rawValue: 1)
                #expect(rule.value == 1)

                log.cancels = true
                input = 2
                subgraph.update(flags: AnyAttribute.Flags(rawValue: 1))
                #expect(log.runs == 2)
                #expect(subgraph.isDirty(flags: AnyAttribute.Flags(rawValue: 1)))
            }
        }
    }

    @Test
    func ruleWithoutValueCancelledThroughItsInputIsNotTold() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                #expect(rule.value == 1)

                log.cancels = true
                input = 2
                let relayLog = Log()
                let relay = Attribute(RelayingRule(source: rule, log: relayLog))
                #expect(relay.value == 11)
                #expect(relayLog.cancelled == [false])
                #expect(relayLog.told == [false])
                #expect(relay.valueState.contains(.dirty))
            }
        }
    }

    @Test
    func ruleThatReadACancelledRuleWhileItRanAsksAgain() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let cycle = Cycle()
                log.cancels = false
                let rule = Attribute(EvaluatingRule(source: $input, cycle: cycle, log: log))
                #expect(rule.value == 1)
                let reader = Attribute(ReadingRule(source: rule, log: Log()))
                #expect(reader.value == 1)
                cycle.reader = reader

                log.cancels = true
                input = 2
                #expect(rule.value == 1)
                #expect(reader.valueState.contains(.dirty))

                log.cancels = false
                #expect(reader.value == 2)
            }
        }
    }

    @Test
    func cancelledFirstEvaluationWithAnInitialValueIsNotModification() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                let log = Log()
                let rule = Attribute(CancellingRule(source: Attribute(value: 1), log: log), initialValue: 5)
                #expect(rule.value == 5)
                log.cancels = false
                #expect(rule.value == 1)
                #expect(log.modified == [false, false])
            }
        }
    }

    @Test
    func deadlineIsRestoredAfterTheGraphIsInvalidated() {
        let graph = Graph()
        let shared = Graph(shared: graph)
        graph.withDeadline(1) {
            graph.invalidate()
        }
        #expect(__OAGGraphGetDeadline(shared) == .max)
    }

    @Test
    func mainThreadHandlerLeavesTheRunningRuleAsItWas() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let rule = Attribute(RelayingRule(source: $input, log: Log()))
                let other = RuleContext<Int>(attribute: Attribute(value: 0))
                #expect(rule.value == 11)

                input = 2
                var cancelled = false
                graph.withDeadline(0) {
                    graph.withMainThreadHandler({ work in
                        other.update {
                            work()
                            cancelled = __OAGGraphCancelUpdateIfNeeded()
                        }
                    }, do: {
                        _ = rule.value
                    })
                }
                #expect(cancelled)
            }
        }
    }

    @Test
    func readerThatIsNotRunningAsksACancelledRuleAgain() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                let owner = Attribute(ReadingRule(source: Attribute(value: 0), log: Log()))
                let above = Attribute(ReadingRule(source: owner, log: Log()))
                #expect(rule.value == 1)
                #expect(above.value == 0)

                log.cancels = true
                input = 2
                #expect(AnyRuleContext(attribute: owner.identifier)[rule] == 1)
                #expect(owner.valueState.contains(.dirty))
                #expect(above.valueState.contains(.dirty))
            }
        }
    }

    @Test
    func sourceMovedDuringACancelledEvaluationIsStillNews() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var trigger: Int
                let log = Log()
                log.cancels = false
                let indirect = IndirectAttribute(source: Attribute(value: 10))
                let rule = Attribute(SwitchingRule(
                    trigger: $trigger,
                    indirect: indirect,
                    replacement: Attribute(value: 20),
                    log: log
                ))
                #expect(rule.value == 10)

                log.cancels = true
                trigger = 2
                #expect(rule.value == 10)

                log.cancels = false
                #expect(rule.value == 20)
                #expect(log.changed == [true, false, true])
            }
        }
    }

    @Test
    func ruleCancelledWithoutAValueIsToldOfALaterSignal() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                @Attribute(value: 0) var signal: Int
                let log = Log()
                log.cancels = false
                let rule = Attribute(CancellingRule(source: $input, log: log))
                #expect(rule.value == 1)

                log.cancels = true
                input = 2
                let signalledLog = Log()
                let signalled = Attribute(SignalledRule(source: rule, log: signalledLog))
                signalled.addInput($signal, token: 0)
                #expect(signalled.value == 1)

                log.cancels = false
                signal = 1
                #expect(signalled.value == 2)
                #expect(signalledLog.modified == [false, true])
            }
        }
    }

    @Test
    func readersOfAReaderOfACancelledRuleAskAgain() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let cycle = Cycle()
                log.cancels = false
                let rule = Attribute(EvaluatingRule(source: $input, cycle: cycle, log: log))
                #expect(rule.value == 1)
                let inner = Attribute(ReadingRule(source: rule, log: Log()))
                let outer = Attribute(ReadingRule(source: inner, log: Log()))
                #expect(outer.value == 1)
                cycle.reader = outer

                log.cancels = true
                input = 2
                #expect(rule.value == 1)
                #expect(outer.valueState.contains(.dirty))

                log.cancels = false
                #expect(outer.value == 2)
            }
        }
    }

    @Test
    func readerThatDidNotReadTheCancelledRuleAgainIsLeftAlone() {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply {
                @Attribute(value: 1) var input: Int
                let log = Log()
                let cycle = Cycle()
                log.cancels = false
                let rule = Attribute(EvaluatingRule(source: $input, cycle: cycle, log: log))
                let reader = Attribute(SometimesReadingRule(source: rule, trigger: Attribute(value: 0), cycle: cycle))
                #expect(rule.value == 1)
                #expect(reader.value == 0)
                cycle.reader = reader

                cycle.reads = false
                log.cancels = true
                input = 2
                #expect(rule.value == 1)
                #expect(!reader.valueState.contains(.dirty))
            }
        }
    }
}
