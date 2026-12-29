import EngineProtocol
import Foundation
import Synchronization
import VFS

/// An empty folder that shows whether two paths lead to one folder.
///
/// The `FileSystem` contract has no file id, and two connections or two mount points show one folder under two paths.
/// What is made through one of them can be seen through the other (transfers.md section 3, step 1).
enum FolderMarker {
    /// Without `item`: the marker of the lister. With it: that of the replacement of this item. The two never have
    /// the same name.
    ///
    /// The name depends on nothing else, so that a later run, also in the next process, finds what an earlier one has
    /// left behind.
    static func name(for job: JobID, item: JobItemID? = nil) -> FileName {
        var bytes = withUnsafeBytes(of: job.uuid) { Array($0) }
        if let item { withUnsafeBytes(of: item.bigEndian) { bytes += $0 } }
        // FNV-1a, as for the names of unfinished files: never `Hasher`, which differs in each process.
        var hash = bytes.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
        // The last bit says which of the two uses it is.
        hash = item == nil ? hash & ~1 : hash | 1
        let digits = String(hash, radix: 16)
        return FileName(
            raw: Data((".cfm-" + String(repeating: "0", count: 16 - digits.count) + digits + ".cfmmark").utf8))
    }

    /// Whether `entry` has the name of a marker. It is somebody else's, of this moment or left behind.
    static func isMarker(_ entry: Entry) -> Bool {
        let (prefix, suffix) = (Data(".cfm-".utf8), Data(".cfmmark".utf8))
        let name = entry.name.raw
        return entry.kind == .directory && name.count == prefix.count + 16 + suffix.count && name.starts(with: prefix)
            && name.suffix(suffix.count) == suffix
            && name.dropFirst(prefix.count).prefix(16).allSatisfy { Data("0123456789abcdef".utf8).contains($0) }
    }

    /// The same as below, and throws if the marker has to stay.
    static func within<Result: Sendable>(
        _ directory: VFSPath, on fileSystem: any FileSystem, named name: FileName,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        let refusal = Mutex<VFSError?>(nil)
        let result = try await within(
            directory, on: fileSystem, named: name, onRefusedRemoval: { error in refusal.withLock { $0 = error } },
            body)
        if let error = refusal.withLock({ $0 }) { throw error }
        return result
    }

    /// Runs `body` while `directory` holds the marker, and removes the marker on every way out. Throws what making it
    /// threw, and an interruption of the removal. `onRefusedRemoval` is called if the marker has to stay.
    static func within<Result: Sendable>(
        _ directory: VFSPath, on fileSystem: any FileSystem, named name: FileName,
        onRefusedRemoval: @Sendable (VFSError) -> Void,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        let marker = try directory.appending(name)
        try Task.checkCancellation()
        do {
            try await fileSystem.createDirectory(marker)
        } catch VFSError.alreadyExists {
            // Nobody else uses this name: an earlier run was interrupted before it could remove the marker.
        } catch {
            if canHaveMadeIt(error) { try await remove(marker, on: fileSystem, onRefusedRemoval) }
            throw error
        }
        let result: Swift.Result<Result, any Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        try await remove(marker, on: fileSystem, onRefusedRemoval)
        return try result.get()
    }

    private static func remove(
        _ marker: VFSPath, on fileSystem: any FileSystem, _ onRefusedRemoval: @Sendable (VFSError) -> Void
    ) async throws {
        do {
            // In a task of its own, which a cancel of this one does not reach.
            try await Task { try await fileSystem.removeIfPresent(marker) }.value
        } catch {
            let recorded = VFSError(recording: error)
            if recorded.isInterruption { throw error }
            onRefusedRemoval(recorded)
        }
    }

    /// The server can have carried out a call whose answer was lost or could not be understood.
    private static func canHaveMadeIt(_ error: any Error) -> Bool {
        switch VFSError(recording: error) {
        case .protocolViolation, .other: true
        case let error: error.isInterruption
        }
    }
}
