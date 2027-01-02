import EngineProtocol
import Synchronization
import VFS

/// The plans of all sessions, in memory only. A plan stays until it is discarded, until it has become a job, or until the
/// session that asked for it ends (transfers.md section 18.3).
final class SyncPlanStore: Sendable {
    struct Stored: Sendable {
        let plan: SyncPlan
        let entries: [SyncPlanEntry]
    }

    static let pageSize = 500

    static let unknownPlan = VFSError.other(
        domain: "EngineService", code: 3, message: "The sync plan is no longer there.")

    /// Each with the request and the session that asked for it.
    let plans = Mutex<[SyncPlanID: (stored: Stored, request: RequestID, session: ObjectIdentifier)]>([:])

    /// The caller makes sure that the session has not ended.
    func add(_ stored: Stored, request: RequestID, session: ObjectIdentifier) {
        plans.withLock { $0[stored.plan.id] = (stored, request, session) }
    }

    /// Throws `unknownPlan`.
    func plan(_ id: SyncPlanID) throws -> Stored {
        guard let plan = plans.withLock({ $0[id]?.stored }) else { throw Self.unknownPlan }
        return plan
    }

    /// The first page is 0. One that does not exist is empty. Throws `unknownPlan`.
    func page(_ id: SyncPlanID, _ page: Int) throws -> SyncPlanPage {
        let entries = try plan(id).entries
        // The number comes from another process.
        let (start, overflows) = page.multipliedReportingOverflow(by: Self.pageSize)
        guard page >= 0, !overflows, start < entries.count else { return SyncPlanPage(entries: [], hasMore: false) }
        let end = min(start + Self.pageSize, entries.count)
        return SyncPlanPage(entries: Array(entries[start..<end]), hasMore: end < entries.count)
    }

    /// Does nothing for an unknown one.
    func remove(_ id: SyncPlanID) { plans.withLock { $0[id] = nil } }

    func remove(of request: RequestID, session: ObjectIdentifier) {
        plans.withLock { plans in
            plans = plans.filter { $0.value.request != request || $0.value.session != session }
        }
    }

    func removeAll(of session: ObjectIdentifier) {
        plans.withLock { plans in plans = plans.filter { $0.value.session != session } }
    }
}
