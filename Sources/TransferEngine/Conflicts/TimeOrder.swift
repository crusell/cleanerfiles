import VFS

/// How two modification times stand to each other (transfers.md section 9.7).
package enum TimeOrder: Sendable, Equatable {
    case older, equal, newer, undetermined
}

extension Timestamp {
    /// `.newer`: self is newer.
    package func order(comparedTo other: Timestamp) -> TimeOrder {
        let second: Int128 = 1_000_000_000
        // 128 bits hold the difference of any two dates that a server can send.
        let mine = Int128(seconds) * second + Int128(nanoseconds)
        let theirs = Int128(other.seconds) * second + Int128(other.nanoseconds)
        let difference = mine - theirs
        // At least 2 s: FAT volumes store times in steps of that, and servers round.
        let tolerance = Int128(max(precision.seconds, other.precision.seconds, 2)) * second
        if abs(difference) <= tolerance { return .equal }
        // Up to 14 hours can be nothing but the offset of an unknown time zone.
        let zoneSpan = 14 * 3600 * second
        if !(zoneKnown && other.zoneKnown), abs(difference) <= zoneSpan + tolerance { return .undetermined }
        return difference > 0 ? .newer : .older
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
