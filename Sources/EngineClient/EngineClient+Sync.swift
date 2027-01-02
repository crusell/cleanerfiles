import EngineProtocol
import VFS

/// What a running comparison reports.
public enum SyncCompareUpdate: Sendable, Equatable {
    case progress(SyncCompareProgress)
    case plan(SyncPlan)  // the last element
}

/// The requests of a sync plan (transfers.md section 18). The engine holds the plan until it is discarded.
extension EngineClient {
    /// Asks at once. Ending the stream early stops the comparison in the engine.
    public func syncCompare(_ spec: SyncSpec) -> AsyncThrowingStream<SyncCompareUpdate, any Error> {
        do {
            return try currentSession().syncCompare(spec)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    /// 500 entries to a page; the first page is 0.
    public func syncPlanPage(_ plan: SyncPlanID, page: Int) async throws -> SyncPlanPage {
        guard case .syncPlanPage(let entries) = try await send(.syncPlanPage(plan, page: page)) else {
            throw VFSError.wrongReply
        }
        return entries
    }

    public func discardSyncPlan(_ plan: SyncPlanID) async throws {
        guard case .done = try await send(.discardSyncPlan(plan)) else { throw VFSError.wrongReply }
    }
}
