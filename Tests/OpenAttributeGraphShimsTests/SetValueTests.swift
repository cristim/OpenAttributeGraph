//
//  SetValueTests.swift
//  OpenAttributeGraphShimsTests

import OpenAttributeGraphShims
import Testing

private final class Log {
    var runs = 0
    var whenCompared: (() -> Void)?
}

private struct CountingRule<Input>: Rule {
    let source: Attribute<Input>
    let log: Log

    var value: Int {
        _ = source.value
        log.runs += 1
        return log.runs
    }
}

/// Plain data whose == ignores a part.
private struct Named: Equatable {
    var name: Int
    var note: Int

    static func == (lhs: Named, rhs: Named) -> Bool { lhs.name == rhs.name }
}

/// Runs code of its own when it is compared.
private struct Observed: Equatable {
    var number: Int
    // Differs, so that equal bits cannot stand in for the comparison.
    var note = 0
    let log: Log

    static func == (lhs: Observed, rhs: Observed) -> Bool {
        let action = lhs.log.whenCompared
        lhs.log.whenCompared = nil
        action?()
        return lhs.number == rhs.number
    }
}

private struct Pair {
    var number: Int
    var log: Log?
}

@MainActor
@Suite(.enabled(if: attributeGraphVendor == .oag))
struct SetValueTests {
    private func withSubgraph(_ body: () -> Void) {
        let graph = Graph()
        let subgraph = Subgraph(graph: graph)
        withExtendedLifetime((graph, subgraph)) {
            subgraph.apply(body)
        }
    }

    @Test
    func onlyAnotherValueIsAChange() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(CountingRule(source: source, log: log))
            #expect(rule.value == 1)

            #expect(!source.setValue(1))
            #expect(rule.value == 1)

            #expect(source.setValue(2))
            #expect(source.value == 2)
            #expect(rule.value == 2)
        }
    }

    @Test
    func theTypeDecidesWhatIsEqual() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: Named(name: 1, note: 1))
            let rule = Attribute(CountingRule(source: source, log: log))
            #expect(rule.value == 1)

            #expect(!source.setValue(Named(name: 1, note: 2)))
            #expect(source.value.note == 1)
            #expect(rule.value == 1)
            #expect(source.setValue(Named(name: 2, note: 2)))
            #expect(rule.value == 2)
        }
    }

    @Test
    func aTypeWithoutEqualityIsComparedByItsParts() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: Pair(number: 1, log: nil))
            #expect(!source.setValue(Pair(number: 1, log: nil)))
            #expect(source.setValue(Pair(number: 1, log: log)))
            #expect(!source.setValue(Pair(number: 1, log: log)))
            #expect(source.setValue(Pair(number: 1, log: Log())))
        }
    }

    @Test
    func aPartOfAValueFollowsTheSameRule() {
        withSubgraph {
            let whole = Attribute(value: Named(name: 1, note: 5))
            let part = whole[offset: { _ in PointerOffset<Named, Int>(byteOffset: MemoryLayout<Int>.stride) }]
            #expect(!part.setValue(5))
            #expect(part.setValue(6))
            #expect(whole.value.note == 6)
        }
    }

    @Test
    func anInvalidatedValueStillCountsAsAChange() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: 1)
            let rule = Attribute(CountingRule(source: source, log: log))
            #expect(rule.value == 1)

            source.invalidateValue()
            #expect(!source.setValue(1))
            #expect(rule.value == 2)
        }
    }

    @Test
    func aComparisonCanReadTheAttribute() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: Observed(number: 1, log: log))
            var seen: Int?
            log.whenCompared = { seen = source.value.number }
            #expect(source.setValue(Observed(number: 2, log: log)))
            #expect(seen == 1)
            #expect(source.value.number == 2)
        }
    }

    @Test
    func aValueSetDuringTheComparisonIsReplaced() {
        withSubgraph {
            let log = Log()
            let source = Attribute(value: Observed(number: 1, log: log))
            log.whenCompared = { _ = source.setValue(Observed(number: 3, log: log)) }
            #expect(source.setValue(Observed(number: 1, note: 1, log: log)))
            #expect(log.whenCompared == nil)
            #expect(source.value.number == 1)
        }
    }
}
