import VFS

/// How two modification times stand to each other (transfers.md section 9.7).
package enum TimeOrder: Sendable, Equatable {
    case older, equal, newer, undetermined
}

extension Timestamp {
    /// `.newer`: self is newer.
    package func order(comparedTo other: Timestamp) -> TimeOrder {
        let difference = nanoseconds(since: other)
        let tolerance = tolerance(comparedTo: other)
        if abs(difference) <= tolerance { return .equal }
        // Up to 14 hours can be nothing but the offset of an unknown time zone.
        let zoneSpan = 14 * 3600 * Self.second
        if !(zoneKnown && other.zoneKnown), abs(difference) <= zoneSpan + tolerance { return .undetermined }
        return difference > 0 ? .newer : .older
    }

    /// In nanoseconds.
    package static let second: Int128 = 1_000_000_000

    /// 128 bits hold the difference of any two dates that a server can send.
    package func nanoseconds(since other: Timestamp) -> Int128 {
        Int128(seconds) * Self.second + Int128(nanoseconds)
            - (Int128(other.seconds) * Self.second + Int128(other.nanoseconds))
    }

    /// How far two times can lie apart and still be equal, in nanoseconds. At least 2 s: FAT volumes store times in steps
    /// of that, and servers round.
    package func tolerance(comparedTo other: Timestamp) -> Int128 {
        Int128(max(precision.seconds, other.precision.seconds, 2)) * Self.second
    }
}

extension TimeOrder {
    /// The date of the source compared with that of the existing entry. Without both there is no order.
    package init(of source: Timestamp?, comparedTo existing: Timestamp?) {
        guard let source, let existing else {
            self = .undetermined
            return
        }
        self = source.order(comparedTo: existing)
    }
}
