//
//  ReadRecorderTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var owner = 0
    var child = 0
    var size = 0
    var changed: [Bool] = []
}

private struct BodyRule: Rule {
    let body: () -> Int

    var value: Int { body() }
}

private struct ChangedRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let log: Log

    mutating func updateValue() {
        let (read, changed) = $source.changedValue()
        log.changed.append(changed)
        value = read
    }
}

private struct HiddenOutputRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int

    mutating func updateValue() {
        let read = source
        Graph.withoutUpdate { value = read }
    }
}

/// Its first evaluation reads through another rule, which reads the input as this one; later ones read it directly.
private struct LendingRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    @Attribute var input: Int
    let log: Log

    mutating func updateValue() {
        _ = trigger
        if hasValue {
            log.changed.append($input.changedValue().changed)
        } else {
            let lender = attribute.identifier
            let input = $input
            value = Attribute(BodyRule { AnyRuleContext(attribute: lender)[input] }).value
        }
    }
}

private struct Proxy {
    var owner: AnyAttribute
    var size: Attribute<Int>
    var seed: Int
}

/// Like the child rule of GeometryReader: every evaluation hands out a new proxy that reads as this attribute.
private struct OwnerRule: StatefulRule {
    typealias Value = Proxy

    let size: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        value = Proxy(owner: attribute.identifier, size: size, seed: log.owner)
    }
}

private struct DoubleRule: Rule, Hashable {
    let source: Attribute<Int>

    var value: Int { source.value * 2 }
}

private struct Layout {
    var owner: AnyAttribute
    var child: Attribute<Layout>?
    var leaf: Int
}

private struct LayoutRule: StatefulRule {
    typealias Value = Layout

    let child: Attribute<Layout>?
    let source: Attribute<Int>
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        value = Layout(owner: attribute.identifier, child: child, leaf: child == nil ? source.value : 0)
    }
}

/// Like a layout computer: the children are read later, through the context of the rule that made the layout.
private func size(of layout: Layout) -> Int {
    layout.child.map { size(of: AnyRuleContext(attribute: layout.owner)[$0]) } ?? layout.leaf
}

private struct Pair {
    var first: Int
    var second: Int
}

private final class Readers {
    var attributes: [Attribute<Int>] = []
    var lender: Attribute<Int>?
}

/// Reads its readers, which read it, while it runs again: they are handed its old value.
private struct CycleRule: StatefulRule {
    typealias Value = Pair

    @Attribute var source: Int
    let readers: Readers

    mutating func updateValue() {
        let read = source
        if hasValue {
            for reader in readers.attributes { _ = reader.value }
            if let lender = readers.lender {
                _ = lender.value
                _ = AnyRuleContext(attribute: lender.identifier)[attribute]
            }
        }
        value = Pair(first: 0, second: read)
    }
}

/// Stores its source once; after that it only reads its reader, which stores for it.
private struct StoredForRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let readers: Readers

    mutating func updateValue() {
        let read = source
        if hasValue {
            for reader in readers.attributes { _ = reader.value }
        } else {
            value = read
        }
    }
}

private struct AskingRule: StatefulRule {
    typealias Value = Int

    @Attribute var input: Pair
    let log: Log

    mutating func updateValue() {
        if hasValue { log.changed.append(Graph.anyInputsChanged(excluding: [])) }
        value = hasValue && log.changed.last == false ? value : input.second
    }
}

private final class Switches {
    var reads = true
}

private struct SwitchedRule: StatefulRule {
    typealias Value = Int

    @Attribute var trigger: Int
    let input: Attribute<Int>
    let switches: Switches
    let log: Log

    mutating func updateValue() {
        log.owner += 1
        _ = trigger
        if switches.reads { _ = input.value }
        value = log.owner
    }
}

private struct SilentRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int
    let switches: Switches

    mutating func updateValue() {
        let read = source
        if switches.reads { value = read }
    }
}

private struct OnceRule: StatefulRule {
    typealias Value = Int

    @Attribute var source: Int

    mutating func updateValue() {
        if !hasValue {
            _ = source
            value = 0
        }
    }
}

/// Reads the size through the proxy, as a view body that uses a GeometryProxy does.
private func makeChild(of proxy: Attribute<Proxy>, log: Log) -> Attribute<Int> {
    Attribute(BodyRule {
        log.child += 1
        let current = proxy.value
        return Graph.withoutUpdate { AnyRuleContext(attribute: current.owner)[current.size] }
    })
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct ReadRecorderTests {
    @Test
    func theChildOfAProxyUpdatesBecauseItsOwnerDoes() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let size = Attribute(value: 1)
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            size.value = 2
            #expect(child.value == 2)
            #expect(child.value == 2)
            #expect(log.owner == 2)
            #expect(log.child == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOwnerThatRanAfterTheInputChangedStaysFresh() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let size = Attribute(BodyRule {
                log.size += 1
                return source.value
            })
            let proxy = Attribute(OwnerRule(size: size, log: log))
            let child = makeChild(of: proxy, log: log)
            #expect(child.value == 1)

            // The owner runs before the child evaluates the size through it, so it never saw the old one.
            source.value = 5
            #expect(child.value == 5)
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [2, 2, 2])

            _ = proxy.value
            #expect(child.value == 5)
            #expect([log.owner, log.child, log.size] == [2, 2, 2])

            source.value = 7
            #expect(child.value == 7)
            #expect([log.owner, log.child, log.size] == [3, 3, 3])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aChainOfLazyReadsEvaluatesEachRuleOnce() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            var layouts: [Attribute<Layout>] = []
            for _ in 0 ..< 6 {
                layouts.insert(Attribute(LayoutRule(child: layouts.first, source: source, log: log)), at: 0)
            }
            var sizes: [Attribute<Int>] = []
            for layout in layouts {
                let above = sizes.last
                sizes.append(Attribute(BodyRule {
                    log.size += 1
                    _ = above?.value
                    return size(of: layout.value)
                }))
            }
            let display = Attribute(BodyRule {
                log.child += 1
                return sizes.reduce(0) { $0 + $1.value }
            })
            func readAll() {
                _ = display.value
                for index in 0 ..< 6 {
                    _ = layouts[index].value
                    _ = sizes[index].value
                }
            }
            readAll()
            #expect([log.owner, log.size, log.child] == [6, 6, 1])

            // Never marked before: its parents still learn when it went stale.
            layouts[5].invalidateValue()
            #expect(display.value == 6)
            readAll()
            #expect([log.owner, log.size, log.child] == [12, 12, 2])

            source.value = 2
            #expect(display.value == 12)
            readAll()
            #expect([log.owner, log.size, log.child] == [18, 18, 3])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOldValueReadWhileTheInputRunsIsNotKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let readers = Readers()
            let source = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            let offset: Attribute<Int> = input[offset: { .of(&$0.second) }]
            let through = IndirectAttribute(source: input)
            readers.attributes = [
                Attribute(BodyRule { input.value.second }),
                Attribute(BodyRule { offset.value }),
                Attribute(BodyRule { through.wrappedValue.second }),
            ]
            #expect(readers.attributes.map(\.value) == [1, 1, 1])

            // A read for a rule that is not running hands the old value out too.
            let lender = Attribute(BodyRule { source.value })
            readers.lender = lender
            #expect(lender.value == 1)

            source.value = 3
            #expect(input.value.second == 3)
            // It was lent the old value of the input, so it has to run again.
            #expect(lender.valueState.contains(.dirty))
            #expect(readers.attributes.map(\.value) == [3, 3, 3])
            #expect(lender.value == 3)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anInputAskedAboutWhileItRunsIsNotKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let readers = Readers()
            let source = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            readers.attributes = [Attribute(AskingRule(input: input, log: log))]
            #expect(readers.attributes[0].value == 1)

            source.value = 2
            #expect(input.value.second == 2)
            #expect(readers.attributes[0].value == 2)
            #expect(log.changed == [false, true])
        }
        withExtendedLifetime(graph) {}
    }

    @Test(arguments: [false, true])
    func anAssignedOrExplicitInputMarksARuleThatDidNotReadIt(explicit: Bool) {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let switches = Switches()
            let source = Attribute(value: 1)
            let input = Attribute(BodyRule { source.value })
            let rule = Attribute(SwitchedRule(trigger: source, input: input, switches: switches, log: log))
            if explicit { rule.addInput(input, token: 0) }
            #expect(rule.value == 1)

            switches.reads = false
            source.value = 2
            #expect(rule.value == 2)
            // An explicit input is a signal, stored by the rule itself; an assignment comes from elsewhere.
            if explicit { _ = input.value } else { input.value = 100 }
            #expect(rule.value == 3)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aChangeThatMissedARunningRuleStillReachesIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let input = Attribute(BodyRule { source.value })
            let owner = Attribute(OnceRule(source: input))
            let reader = Attribute(BodyRule {
                _ = owner.value
                let read = AnyRuleContext(attribute: owner.identifier)[input]
                if read == 1 {
                    source.value = 2
                }
                return read
            })
            #expect(reader.value == 1)

            // The owner runs again and stores nothing, so only the input can mark it for the reader.
            _ = owner.value
            #expect(input.value == 2)
            #expect(reader.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aStoreThatMissesARunningRuleBehindAnotherStillReachesIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let readers = Readers()
            let source = Attribute(value: 1)
            let other = Attribute(value: 1)
            let input = Attribute(CycleRule(source: source, readers: readers))
            let signal = Attribute(BodyRule { other.value })
            let owner = Attribute(BodyRule { 0 })
            owner.addInput(signal, token: 0)
            let reader = Attribute(BodyRule {
                _ = owner.value
                let read = AnyRuleContext(attribute: owner.identifier)[input].second
                _ = signal.value
                _ = owner.value
                return read
            })
            #expect(reader.value == 1)

            // While the input runs again, the reader is handed its old value and then misses the signal's store.
            readers.attributes = [reader]
            other.value = 2
            source.value = 2
            #expect(input.value.second == 2)
            #expect(reader.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadThatFindsNoValueIsHandedToo() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let switches = Switches()
            let source = Attribute(value: 1)
            let input = Attribute(SilentRule(source: source, switches: switches))
            let weakly = WeakAttribute(input)
            let reader = Attribute(BodyRule { weakly.value ?? -1 })
            #expect(reader.value == 1)

            switches.reads = false
            input.invalidateValue()
            #expect(reader.value == -1)

            switches.reads = true
            #expect(input.value == 1)
            #expect(reader.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForARuleThatIsNotRunningLeavesTheChangeForIt() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(ChangedRule(source: source, log: log))
            let context = AnyRuleContext(attribute: rule.identifier)
            #expect(rule.value == 1)
            #expect(context.changedValue(of: source).changed == false)

            source.value = 2
            #expect(context.changedValue(of: source).changed == true)
            #expect(rule.value == 2)
            #expect(log.changed == [true, true])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadForAMissingRuleRecordsNothing() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let child = Subgraph(graph: graph)
            let gone = child.apply { Attribute(value: 0) }
            child.invalidate()
            let reader = Attribute(BodyRule {
                AnyRuleContext(attribute: gone.identifier)[source] + AnyRuleContext(attribute: .nil)[source]
            })
            #expect(reader.value == 2)

            source.value = 5
            #expect(reader.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadIsAnInputOfItsOwner() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let owner = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            let reader = Attribute(BodyRule {
                log.child += 1
                return DoubleRule(source: source).cachedValue(owner: owner.identifier)
            })
            #expect(owner.value == 1)
            #expect(reader.value == 2)

            source.value = 3
            #expect(owner.value == 2)
            #expect(reader.value == 2)
            #expect(log.child == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadThroughARunningRuleThatIsNotCurrentCountsAsItsRead() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let trigger = Attribute(value: 1)
            let input = Attribute(value: 1)
            let rule = Attribute(LendingRule(trigger: trigger, input: input, log: log))
            #expect(rule.value == 1)

            trigger.value = 2
            _ = rule.value
            #expect(log.changed == [false])
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideAContextUpdateCountsAsTheRulesRead() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let rule = Attribute(BodyRule { 0 })
            let context = AnyRuleContext(attribute: rule.identifier)
            #expect(rule.value == 0)

            context.update { _ = source.value }
            #expect(context.changedValue(of: source).changed == false)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aCachedReadThatFindsOneIsAnInputOfItsOwner() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let creator = Attribute(value: 0)
            let owner = Attribute(BodyRule {
                log.owner += 1
                return log.owner
            })
            #expect(DoubleRule(source: source).cachedValue(owner: creator.identifier) == 2)
            let reader = Attribute(BodyRule {
                log.child += 1
                return DoubleRule(source: source).cachedValueIfExists(owner: owner.identifier) ?? -1
            })
            #expect(owner.value == 1)
            #expect(reader.value == 2)

            source.value = 3
            #expect(owner.value == 2)
            #expect(reader.value == 2)
            #expect(log.child == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anInputAssignedAfterAReadThroughAStaleRuleIsNotMissed() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let input = Attribute(value: 1)
            let trigger = Attribute(value: 1)
            let lender = Attribute(BodyRule { trigger.value })
            let rule = Attribute(BodyRule {
                log.owner += 1
                if log.owner == 1 { _ = lender.value }
                let read = AnyRuleContext(attribute: lender.identifier)[input]
                if log.owner == 2 { input.value = 2 }
                return read
            })
            #expect(rule.value == 1)

            // Both rules are stale; the second evaluation reads through the lender without evaluating it.
            trigger.value = 2
            #expect(rule.value == 1)
            #expect(lender.value == 2)
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleBehindOneThatAStoreMarksIsNotMissed() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let readers = Readers()
            let source = Attribute(value: 1)
            let other = Attribute(value: 1)
            let constant = Attribute(value: 1)
            let stored = Attribute(StoredForRule(source: source, readers: readers))
            let lender = Attribute(BodyRule { constant.value })
            let stale = Attribute(BodyRule { other.value })
            let outside = Attribute(BodyRule { lender.value })
            let rule = Attribute(BodyRule {
                log.owner += 1
                if log.owner == 1 { _ = lender.value + stale.value }
                let read = AnyRuleContext(attribute: lender.identifier)[stored]
                if log.owner == 2 {
                    let context = AnyRuleContext(attribute: stored.identifier).unsafeCast(to: Int.self)
                    context.update { context.value = 2 }
                    _ = outside.value
                }
                return read
            })
            #expect(rule.value == 1)
            #expect(outside.value == 1)
            readers.attributes = [rule]

            other.value = 2
            source.value = 2
            #expect(lender.value == 1)
            // Evaluates `rule`, which takes the old value through `lender` and then stores the new one.
            #expect(stored.value == 2)
            #expect(log.owner == 2)
            #expect(stale.value == 2)
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideWithoutUpdateIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let shown = Attribute(value: 10)
            let hidden = Attribute(value: 1)
            let cached = Attribute(value: 1)
            let weakly = Attribute(value: 100)
            let weakReference = WeakAttribute(weakly)
            let rule = Attribute(BodyRule {
                log.owner += 1
                return shown.value + Graph.withoutUpdate {
                    hidden.value + DoubleRule(source: cached).cachedValue(owner: nil) + (weakReference.value ?? 0)
                }
            })
            #expect(rule.value == 113)

            hidden.value = 2
            cached.value = 3
            weakly.value = 200
            #expect(rule.value == 113)
            #expect(log.owner == 1)

            shown.value = 20
            #expect(rule.value == 228)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aSubgraphUpdateInsideARuleIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let log = Log()
            let source = Attribute(value: 1)
            let updated = Subgraph(graph: graph)
            let inner = updated.apply { Attribute(BodyRule {
                log.child += 1
                return source.value
            }) }
            inner.flags = AnyAttribute.Flags(rawValue: 1)
            let outer = Attribute(BodyRule {
                log.owner += 1
                Graph.withoutUpdate { updated.update(flags: AnyAttribute.Flags(rawValue: 1)) }
                return log.owner
            })
            #expect(outer.value == 1)
            #expect(log.child == 1)

            source.value = 2
            #expect(outer.value == 1)
            withExtendedLifetime(updated) {}
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aReadInsideSubgraphApplyIsNoInput() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let applied = Subgraph(graph: graph)
            let rule = Attribute(BodyRule { applied.apply { source.value } })
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 1)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func aRuleEvaluatedInsideWithoutUpdateStillRecordsItsInputs() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let inner = Attribute(BodyRule { source.value })
            let outer = Attribute(BodyRule { Graph.withoutUpdate { inner.value } })
            #expect(outer.value == 1)

            source.value = 2
            #expect(inner.value == 2)
        }
        withExtendedLifetime(graph) {}
    }

    @Test
    func anOutputSetInsideWithoutUpdateIsKept() {
        let graph = Graph()
        Subgraph(graph: graph).apply {
            let source = Attribute(value: 1)
            let rule = Attribute(HiddenOutputRule(source: source))
            #expect(rule.value == 1)

            source.value = 2
            #expect(rule.value == 2)
        }
        withExtendedLifetime(graph) {}
    }
}
