import EngineProtocol
import VFS

/// What the summary of a job says of its ended items (transfers.md section 13).
/// It keeps counts per group of errors and per warning code, nothing per item.
package struct OutcomeTally: Sendable, Equatable {
    /// Errors of one case are one group, whatever their associated values. The order of the keys is that of the cases,
    /// and decides between groups with equal counts.
    private struct Group: Hashable, Comparable, Sendable {
        var rank: Int
        /// Only for `other`.
        var domain = ""
        var code = 0

        init(_ error: VFSError) {
            switch error {
            case .notFound: rank = 0
            case .alreadyExists: rank = 1
            case .permissionDenied: rank = 2
            case .notADirectory: rank = 3
            case .isADirectory: rank = 4
            case .directoryNotEmpty: rank = 5
            case .insufficientSpace: rank = 6
            case .quotaExceeded: rank = 7
            case .nameInvalid: rank = 8
            case .readOnly: rank = 9
            case .unsupported: rank = 10
            case .authenticationFailed: rank = 11
            case .hostKeyRejected: rank = 12
            case .certificateRejected: rank = 13
            case .connectionLost: rank = 14
            case .timedOut: rank = 15
            case .serverBusy: rank = 16
            case .hostNotFound: rank = 17
            case .connectionRefused: rank = 18
            case .cancelled: rank = 19
            case .protocolViolation: rank = 20
            case .other(let domain, let code, _):
                rank = 21
                self.domain = domain
                self.code = code
            }
        }

        static func < (first: Group, second: Group) -> Bool {
            (first.rank, first.domain, first.code) < (second.rank, second.domain, second.code)
        }
    }

    private var errors: [Group: JobSummary.ErrorCount] = [:]
    private var warned = 0
    /// How many warned items carry each code.
    private var warnings: [String: Int] = [:]

    package init() {}

    package init(_ items: [TransferItem]) {
        for item in items { add(item.item) }
    }

    /// Ignores an item that has not ended or was cancelled.
    package mutating func add(_ item: JobItem) {
        count(item, by: 1)
    }

    /// Takes back one that was added, for an item that is performed again.
    package mutating func remove(_ item: JobItem) {
        count(item, by: -1)
    }

    /// The expansion ended with an error that no item carries.
    package mutating func addExpansionError(_ error: VFSError) {
        count(error, by: 1)
    }

    package var summary: JobSummary {
        let frequent = errors.sorted {
            $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key
        }
        return JobSummary(
            warned: warned, frequentErrors: frequent.prefix(5).map(\.value), warnings: warnings.keys.sorted())
    }

    private mutating func count(_ item: JobItem, by sign: Int) {
        var codes: Set<String> = []
        switch item.state {
        case .done:
            codes = Set(item.warnings)
            if case .downgraded(let reason) = item.verification { codes.insert(reason) }
        case .skipped:
            codes = Set(item.warnings)
        case .failed:
            if let error = item.lastError { count(error, by: sign) }
        case .pending, .running, .needsDecision, .awaitingChildren, .verifying, .paused, .waitingForConnection,
            .retryWait, .cancelled:
            break
        }
        guard !codes.isEmpty else { return }
        warned += sign
        for code in codes {
            let total = warnings[code, default: 0] + sign
            warnings[code] = total > 0 ? total : nil
        }
    }

    /// The error that is added first stands for its group.
    private mutating func count(_ error: VFSError, by sign: Int) {
        let group = Group(error)
        var entry = errors[group] ?? JobSummary.ErrorCount(error: error, count: 0)
        entry.count += sign
        errors[group] = entry.count > 0 ? entry : nil
    }
}
