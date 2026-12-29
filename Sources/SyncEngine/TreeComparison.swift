import EngineProtocol
import Foundation
import TransferEngine
import VFS

/// Compares two directory trees and says what the mode does with each difference (transfers.md section 18.3). It changes
/// nothing on either side.
package struct TreeComparison: Sendable {
    package struct Result: Sendable {
        package var plan: SyncPlan
        package var entries: [SyncPlanEntry]
    }

    /// Items compared so far, and the path that is being read, below both roots.
    package typealias Progress = @Sendable (_ itemsCompared: Int, _ currentPath: VFSPath) async -> Void

    private let spec: SyncSpec
    private let left: any FileSystem
    private let right: any FileSystem

    package init(spec: SyncSpec, left: any FileSystem, right: any FileSystem) {
        self.spec = spec
        self.left = left
        self.right = right
    }

    /// Throws for a root that is missing, not a directory, not readable or in the other one, and for a connection that fails.
    /// An item that cannot be read is an entry of its own.
    package func run(id: SyncPlanID, createdAt: Date, progress: @escaping Progress = { _, _ in }) async throws
        -> Result
    {
        let walk = try await Walk(
            spec: spec, left: ComparedSide(fileSystem: left, location: spec.left),
            right: ComparedSide(fileSystem: right, location: spec.right), progress: progress)
        let walked = try await walk.entries()
        var entries = walked.entries
        for index in entries.indices { walk.modeRules.decide(&entries[index], obstacle: walked.obstacles[index]) }
        let plan = SyncPlan(
            id: id, spec: spec, createdAt: createdAt, reconnectedDuringCompare: false,
            counts: .counting(entries))
        return Result(plan: plan, entries: entries)
    }
}
