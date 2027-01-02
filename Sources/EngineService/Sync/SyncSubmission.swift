import EngineProtocol
import Foundation
import SyncEngine
import Synchronization
import TransferEngine

/// The plans that have become jobs. Only ids, so they may stay until the engine exits.
final class SubmittedPlans: Sendable {
    private let ids = Mutex<Set<SyncPlanID>>([])

    func contains(_ id: SyncPlanID) -> Bool { ids.withLock { $0.contains(id) } }
    func insert(_ id: SyncPlanID) { ids.withLock { _ = $0.insert(id) } }
}

extension JobHost {
    /// Puts a `submit` in line, like `enqueue`. The plan of a sync is looked up at once, so a discard that comes later
    /// does not take it away. It stays in `plans` until the queue has accepted the job.
    func enqueueSubmission(of spec: JobSpec, plans: SyncPlanStore) -> Work {
        guard case .syncExecution(let id, _) = spec.operation else {
            return enqueue {
                var spec = spec
                var items: [PlannedItem]?
                if case .uploadEditedFile(let cachedFile, _, _, _) = spec.operation {
                    let size = try? URL(filePath: cachedFile).resourceValues(forKeys: [.fileSizeKey]).fileSize
                    items = try spec.operation.plannedItems
                    items?[0].size = UInt64(size ?? 0)
                    // `ifRemoteChanged` asks about the file, and nothing else is to ask.
                    spec.conflictPolicy = .overwrite
                }
                return .jobID(try await $0.submit(spec, items: items))
            }
        }
        let stored: SyncPlanStore.Stored
        do { stored = try plans.plan(id) } catch { return { throw error } }
        return enqueue { [submittedPlans] queue in
            // An earlier submit of the same plan. `plans` cannot tell: the plan may also have been discarded meanwhile.
            if submittedPlans.contains(id) { throw SyncPlanStore.unknownPlan }
            let (spec, items) = try SyncExecution.job(for: stored.plan, entries: stored.entries, spec: spec)
            let job = try await queue.submit(spec, items: items, sync: stored.plan.spec)
            submittedPlans.insert(id)
            plans.remove(id)
            return .jobID(job)
        }
    }
}
