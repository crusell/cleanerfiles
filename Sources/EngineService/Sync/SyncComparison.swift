import EngineProtocol
import SyncEngine
import Synchronization
import TransferEngine
import VFS

/// Compares two trees for `syncCompare` (transfers.md section 18.3). It is no job.
struct SyncComparison: Sendable {
    private static let interval = Duration.milliseconds(250)

    let engine: Engine

    /// `onProgress` gets how many items have been compared and the path below both roots: at once, then at most once per
    /// 250 ms. A connection that is lost is waited for while its pool connects again. Throws when the pool has given up
    /// and when the user has disconnected.
    func run(
        _ spec: SyncSpec, onProgress: @escaping @Sendable (_ itemsCompared: Int, _ currentPath: VFSPath) -> Void
    ) async throws -> SyncPlanStore.Stored {
        let clock = engine.clock
        let comparison = TreeComparison(
            spec: spec, left: try await engine.fileSystem(spec.left.fileSystem),
            right: try await engine.fileSystem(spec.right.fileSystem),
            reconnect: { [engine] in try await engine.fileSystemAfterLoss($0) }, sleep: clock.sleep)
        let lastSent = Mutex<Duration?>(nil)
        let result = try await comparison.run(id: SyncPlanID(), createdAt: clock.date()) { items, path in
            let isDue = lastSent.withLock { last in
                let now = clock.now()
                if let last, now - last < Self.interval { return false }
                last = now
                return true
            }
            if isDue { onProgress(items, path) }
        }
        return SyncPlanStore.Stored(plan: result.plan, entries: result.entries)
    }
}
