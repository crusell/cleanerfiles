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
        let hash = FileName.hash(of: bytes)
        // The last bit says which of the two uses it is.
        return .hashed(item == nil ? hash & ~1 : hash | 1, ".cfmmark")
    }

    /// Whether `entry` has the name of a marker. It is somebody else's, of this moment or left behind.
    static func isMarker(_ entry: Entry) -> Bool {
        let (prefix, suffix) = (Data(".cfm-".utf8), Data(".cfmmark".utf8))
        let name = entry.name.raw
        return entry.kind == .directory && name.count == prefix.count + 16 + suffix.count && name.starts(with: prefix)
            && name.suffix(suffix.count) == suffix
            && name.dropFirst(prefix.count).prefix(16).allSatisfy { Data("0123456789abcdef".utf8).contains($0) }
    }

    /// The folders that can hold the marker of `item` if a run of it ended before it could remove the marker. All are on
    /// the file system of its destination.
    static func places(of item: TransferItem) -> [VFSPath] {
        let isRename = item.item.action == .moveByRename
        guard let target = item.target?.path, isRename || item.item.action == .copy else { return [] }
        var places: [VFSPath?] = []
        // `ConflictCheck.isMovedOntoItself`, and the check for a rename between two folders.
        if isRename || item.removeSourceAfter { places.append(target.parent) }
        if isRename { places.append(item.item.source?.path.parent) }
        // `ReplacedEntry`. A choice for all conflicts of the job is not in the item, so none can be one too.
        switch item.item.conflict?.decision {
        case nil, .replaceFolder, .replace: places.append(target)
        default: break
        }
        return places.compactMap(\.self)
    }

    /// Removes the marker that an earlier run of `item` has left. Whatever cannot be removed stays without an error.
    static func removeLeftBehind(by item: TransferItem, on fileSystem: any FileSystem) async {
        let name = name(for: item.item.jobID, item: item.item.id)
        for place in places(of: item) { await removeLeftBehind(name, in: place, on: fileSystem) }
    }

    /// The same of the marker `name` in one folder.
    static func removeLeftBehind(_ name: FileName, in place: VFSPath, on fileSystem: any FileSystem) async {
        guard let marker = try? place.appending(name),
            let entry = try? await fileSystem.entryIfPresent(at: marker), entry.kind == .directory,
            (try? await isEmpty(marker, on: fileSystem)) == true
        else { return }
        try? await fileSystem.removeIfPresent(marker, isDirectory: true)
    }

    private static func isEmpty(_ folder: VFSPath, on fileSystem: any FileSystem) async throws -> Bool {
        for try await batch in fileSystem.list(folder) where !batch.isEmpty { return false }
        return true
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
            try await Task { try await fileSystem.removeIfPresent(marker, isDirectory: true) }.value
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
