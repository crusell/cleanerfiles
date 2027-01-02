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

    /// Returns the file system of a connection that was lost once it is connected again. Throws when that is given up, and
    /// when its task is cancelled.
    package typealias Reconnect = @Sendable (FileSystemID) async throws -> any FileSystem

    private let spec: SyncSpec
    private let left: any FileSystem
    private let right: any FileSystem
    private let reconnect: Reconnect?
    private let retry: RetryPolicy
    private let sleep: @Sendable (Duration) async throws -> Void

    /// Without `reconnect`, a connection that is lost ends the comparison.
    package init(
        spec: SyncSpec, left: any FileSystem, right: any FileSystem, reconnect: Reconnect? = nil,
        retry: RetryPolicy = RetryPolicy(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.spec = spec
        self.left = left
        self.right = right
        self.reconnect = reconnect
        self.retry = retry
        self.sleep = sleep
    }

    /// Throws for a root that is missing, not a directory, not readable or in the other one, for a connection that is lost
    /// for good, and for a server that stays busy. An item that cannot be read is an entry of its own.
    package func run(id: SyncPlanID, createdAt: Date, progress: @escaping Progress = { _, _ in }) async throws
        -> Result
    {
        let first = connection(to: spec.left.fileSystem)
        let isShared = spec.left.fileSystem == spec.right.fileSystem
        let second = isShared ? first : connection(to: spec.right.fileSystem)
        let walk = try await Walk(
            spec: spec, left: ComparedSide(fileSystem: left, location: spec.left, connection: first),
            right: ComparedSide(fileSystem: right, location: spec.right, connection: second), progress: progress)
        let entries = try await walk.entries()
        let plan = SyncPlan(
            id: id, spec: spec, createdAt: createdAt, reconnectedDuringCompare: await walk.hasReconnected,
            counts: .counting(entries))
        return Result(plan: plan, entries: entries)
    }

    private func connection(to id: FileSystemID) -> ComparedConnection {
        guard let reconnect else { return ComparedConnection(retry: retry, sleep: sleep) }
        return ComparedConnection(reconnect: { try await reconnect(id) }, retry: retry, sleep: sleep)
    }
}
