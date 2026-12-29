import TestSupport
import Testing
import TransferEngine
import VFS

// transfers.md section 9.7, with the numbers of the document written out.

private func time(
    _ seconds: Int64, _ nanoseconds: Int32 = 0, _ precision: Timestamp.Precision = .second, zone: Bool = true
) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: nanoseconds, precision: precision, zoneKnown: zone)
}

private let base: Int64 = 1_700_000_000
/// 14 hours.
private let zoneSpan: Int64 = 50_400

/// Two precisions and the tolerance that applies to them, in seconds.
private let tolerances: [(Timestamp.Precision, Timestamp.Precision, Int64)] = [
    (.nanosecond, .nanosecond, 2),
    (.second, .second, 2),
    (.minute, .minute, 60),
    (.day, .day, 86_400),
    // The coarser one counts.
    (.nanosecond, .second, 2),
    (.nanosecond, .minute, 60),
    (.second, .minute, 60),
    (.nanosecond, .day, 86_400),
    (.second, .day, 86_400),
    (.minute, .day, 86_400),
]

private let zones: [(Bool, Bool)] = [(false, true), (true, false), (false, false)]

/// Both orders of the pair, so that a swap of precisions or zones is covered too.
private func expectOrder(
    _ later: Timestamp, _ earlier: Timestamp, _ expected: TimeOrder, sourceLocation: SourceLocation = #_sourceLocation
) {
    let mirrored: [TimeOrder: TimeOrder] = [
        .newer: .older, .older: .newer, .equal: .equal, .undetermined: .undetermined,
    ]
    #expect(later.order(comparedTo: earlier) == expected, sourceLocation: sourceLocation)
    #expect(earlier.order(comparedTo: later) == mirrored[expected], sourceLocation: sourceLocation)
}

@Suite(.tags(.unit))
struct Unit_Transfer_ConflictsTime {
    @Test(arguments: tolerances)
    func timesWithinTheToleranceAreEqual(
        first: Timestamp.Precision, second: Timestamp.Precision, tolerance: Int64
    ) {
        for (a, b) in [(first, second), (second, first)] {
            let earlier = time(base, 0, b)
            expectOrder(time(base, 0, a), earlier, .equal)
            expectOrder(time(base + tolerance, 0, a), earlier, .equal)
            expectOrder(time(base + tolerance, 1, a), earlier, .newer)
        }
    }

    @Test(arguments: tolerances)
    func anUnknownZoneMakesUpToFourteenHoursUndetermined(
        first: Timestamp.Precision, second: Timestamp.Precision, tolerance: Int64
    ) {
        for (a, b) in [(first, second), (second, first)] {
            for (zoneA, zoneB) in zones {
                let earlier = time(base, 0, b, zone: zoneB)
                func later(_ seconds: Int64, _ nanoseconds: Int32 = 0) -> Timestamp {
                    time(base + seconds, nanoseconds, a, zone: zoneA)
                }
                expectOrder(later(tolerance), earlier, .equal)
                expectOrder(later(tolerance, 1), earlier, .undetermined)
                expectOrder(later(zoneSpan + tolerance), earlier, .undetermined)
                expectOrder(later(zoneSpan + tolerance, 1), earlier, .newer)
            }
        }
    }

    @Test func withKnownZonesFourteenHoursAreAnOrder() {
        expectOrder(time(base + zoneSpan), time(base), .newer)
        expectOrder(time(base + 3), time(base), .newer)
    }

    @Test func nanosecondsCount() {
        expectOrder(time(base + 2, 500_000_000), time(base, 500_000_000), .equal)
        expectOrder(time(base + 2, 500_000_001), time(base, 500_000_000), .newer)
        expectOrder(time(base + 3, 0), time(base, 999_999_999), .newer)
        // Before 1970: the seconds are negative, the nanoseconds count forwards.
        expectOrder(time(-1, 999_999_999), time(-3, 999_999_999), .equal)
        expectOrder(time(0), time(-3, 999_999_999), .newer)
    }

    @Test func extremeDatesFromAServerDoNotTrap() {
        for zone in [true, false] {
            let first = time(.min, .min, .day, zone: zone)
            let last = time(.max, .max, .nanosecond, zone: zone)
            expectOrder(last, first, .newer)
            expectOrder(last, time(base), .newer)
            expectOrder(time(base), first, .newer)
            expectOrder(first, first, .equal)
            expectOrder(last, last, .equal)
        }
    }

    @Test func aMissingDateIsUndetermined() {
        #expect(TimeOrder(of: nil, comparedTo: time(base)) == .undetermined)
        #expect(TimeOrder(of: time(base), comparedTo: nil) == .undetermined)
        #expect(TimeOrder(of: nil, comparedTo: nil) == .undetermined)
    }

    @Test func theOrderIsThatOfTheSource() {
        #expect(TimeOrder(of: time(base + 10), comparedTo: time(base)) == .newer)
        #expect(TimeOrder(of: time(base), comparedTo: time(base + 10)) == .older)
        #expect(TimeOrder(of: time(base), comparedTo: time(base + 1)) == .equal)
    }

    @Test func undeterminedCountsAsNotNewer() {
        let order = TimeOrder(of: time(base + 3_600, zone: false), comparedTo: time(base))
        #expect(
            ConflictRules.action(
                for: .fileExists, policy: .overwriteIfNewer, decision: nil, remembered: nil, isTopLevel: true,
                order: order) == .skipUnclearDate)
    }
}
