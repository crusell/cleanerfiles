import EngineProtocol
import TransferEngine
import VFS

/// How two files differ (transfers.md sections 9.7, 18.3 step 5 and 18.5). The times are compared with each other,
/// never with the clock of the Mac.
struct FileComparison: Sendable {
    private let compareBy: SyncSpec.Comparison
    /// Nil for two-way.
    private let destination: ModeRules.Side?
    /// Whether what is copied to a side keeps the time of its source.
    private let leftKeepsTimes: Bool
    private let rightKeepsTimes: Bool

    init(spec: SyncSpec, left: Capabilities, right: Capabilities) {
        compareBy = spec.compareBy
        destination = spec.destination
        // A copy between two local folders keeps the date whatever the option says (transfers.md section 11).
        let isLocal = spec.left.fileSystem == .local && spec.right.fileSystem == .local
        let preserves = isLocal || spec.preserveModified
        leftKeepsTimes = preserves && (left.setModified || left.setModifiedOnWrite)
        rightKeepsTimes = preserves && (right.setModified || right.setModifiedOnWrite)
    }

    /// Two-way with a side whose times say only when it was written.
    private var cannotTrustTimes: Bool { destination == nil && !(leftKeepsTimes && rightKeepsTimes) }

    /// Whether a more precise time could show a change that the listing hides, or an order where the listing has no zone.
    func needsPreciseTimes(_ left: Entry, _ right: Entry) -> Bool {
        guard compareBy == .sizeAndModified, !cannotTrustTimes, let size = left.size, size == right.size,
            let first = left.modified, let second = right.modified,
            first.isCoarse || second.isCoarse
        else { return false }
        return switch first.order(comparedTo: second) {
        case .equal: abs(first.nanoseconds(since: second)) > 2 * Timestamp.second
        case .undetermined: !Self.isZoneOffset(first, second)
        case .newer, .older: false
        }
    }

    /// `hasSameChecksum` is nil when none were made.
    func difference(_ left: Entry, _ right: Entry, hasSameChecksum: Bool?) -> SyncPlanEntry.Difference {
        let order = TimeOrder(of: left.modified, comparedTo: right.modified)
        if let hasSameChecksum {
            if hasSameChecksum { return .identical }
        } else if let size = left.size, size == right.size, isSame(left.modified, right.modified, order) {
            return .identical
        }
        if cannotTrustTimes, let first = left.modified, let second = right.modified,
            abs(first.nanoseconds(since: second)) < 60 * Timestamp.second
        {
            return .differentUndetermined
        }
        return switch order {
        case .newer: .leftNewer
        case .older: .rightNewer
        case .equal, .undetermined: .differentUndetermined
        }
    }

    /// For two files of the same size.
    private func isSame(_ left: Timestamp?, _ right: Timestamp?, _ order: TimeOrder) -> Bool {
        switch compareBy {
        case .sizeOnly: return true
        case .checksum: return false
        case .sizeAndModified: break
        }
        if order == .equal || cannotTrustTimes { return true }
        // A destination that keeps no times has the time of the upload, which is later than the source's.
        switch destination {
        case .left where !leftKeepsTimes && order == .newer: return true
        case .right where !rightKeepsTimes && order == .older: return true
        default: break
        }
        // A missing time leaves the pair undetermined on purpose, although the sizes are equal: nothing says that the
        // source has not changed. Mirror therefore copies it on every run.
        guard let left, let right, !(left.zoneKnown && right.zoneKnown) else { return false }
        return Self.isZoneOffset(left, right)
    }

    /// A whole number of half hours, up to 14 hours, can be nothing but the offset of a time zone or of daylight saving.
    private static func isZoneOffset(_ first: Timestamp, _ other: Timestamp) -> Bool {
        let distance = abs(first.nanoseconds(since: other))
        let step = 1_800 * Timestamp.second
        let steps = (distance + step / 2) / step
        return steps <= 28 && abs(distance - steps * step) <= first.tolerance(comparedTo: other)
    }
}

extension Timestamp {
    /// As the listings of FTP have it, where `stat` can know more.
    var isCoarse: Bool { precision == .minute || precision == .day }
}
