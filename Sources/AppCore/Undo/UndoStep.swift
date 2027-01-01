import EngineProtocol
import Foundation
import LocalFS
import VFS

public enum UndoDirection: Hashable, Sendable { case undo, redo }

/// What Undo or Redo would do now. The text for the user belongs to whoever shows it.
public struct UndoOffer: Equatable, Sendable {
    public enum Kind: Hashable, Sendable { case move, rename, trash }

    public let kind: Kind
    public let count: Int
    public var obstacle: UndoObstacle?

    package init(kind: Kind, count: Int, obstacle: UndoObstacle? = nil) {
        self.kind = kind
        self.count = count
        self.obstacle = obstacle
    }
}

/// Why it is not possible now.
public enum UndoObstacle: Hashable, Sendable {
    /// Of an item, or the one that a move went to.
    case folderIsMissing
    /// All of them, for example because the Trash was emptied.
    case itemsAreMissing
    /// A move between volumes copies and deletes, and folders would lose what the copy does not have.
    case needsOneVolume
    /// The last undo or redo has not ended.
    case isUnderWay
}

/// A job of the user that can be undone (transfers.md section 17). It is on one side of the `UndoManager` at a time.
@MainActor final class UndoStep {
    struct Change: Equatable, Sendable {
        let from: VFSPath
        /// Where the item is after the job.
        let to: VFSPath
    }

    let spec: JobSpec
    let kind: UndoOffer.Kind
    /// The last job that has done it.
    var job: JobID
    /// What that job has changed.
    var changes: [Change]
    var obstacle: UndoObstacle?

    init?(_ job: Job, _ items: [JobItem]) {
        guard let kind = Self.kind(of: job.spec.operation) else { return nil }
        (spec, self.job, self.kind) = (job.spec, job.id, kind)
        changes = Self.changes(job.spec.operation, items)
        if changes.isEmpty { return nil }
    }

    var offer: UndoOffer { UndoOffer(kind: kind, count: changes.count, obstacle: obstacle) }

    /// nil for a job that cannot be undone: only these three, and only between local folders.
    static func kind(of operation: JobSpec.Operation) -> UndoOffer.Kind? {
        switch operation {
        case .move(let sources, let directory):
            (sources.map(\.location) + [directory]).allSatisfy { $0.fileSystem == .local } ? .move : nil
        case .trash(let targets): targets.allSatisfy { $0.fileSystem == .local } ? .trash : nil
        case .renameBatch(let directory, _): directory.fileSystem == .local ? .rename : nil
        default: nil
        }
    }

    /// Of the items that the job names itself, those that are done. One that went to the Trash without a known place is
    /// left out, and so is a folder that was merged: what was in the other folder before would move with it.
    static func changes(_ operation: JobSpec.Operation, _ items: [JobItem]) -> [Change] {
        let named: Set<Location>? =
            if case .move(let sources, _) = operation { Set(sources.map(\.location)) } else { nil }
        return items.compactMap { item in
            guard item.state == .done, item.conflict?.decision != .merge, let source = item.source,
                named?.contains(source) != false, let to = item.resultPath ?? item.destination?.path
            else { return nil }
            return Change(from: source.path, to: to)
        }
    }

    func specs(_ direction: UndoDirection) -> [JobSpec] {
        direction == .redo ? [spec] : reverse
    }

    /// One job for each folder that items go back to.
    private var reverse: [JobSpec] {
        var folders: [VFSPath] = []
        var byFolder: [VFSPath: [Change]] = [:]
        for change in changes {
            guard let folder = change.from.parent else { continue }
            if byFolder[folder] == nil { folders.append(folder) }
            byFolder[folder, default: []].append(change)
        }
        return folders.map { folder in
            let changes = byFolder[folder] ?? []
            let place = Location(fileSystem: .local, path: folder)
            return JobSpec(
                operation: kind == .rename
                    ? .renameBatch(
                        directory: place, renames: changes.map { RenamePair(from: $0.to.last, to: $0.from.last) })
                    : .move(
                        sources: changes.map { change in
                            SourceRef(
                                location: Location(fileSystem: .local, path: change.to),
                                newName: change.to.last == change.from.last ? nil : change.from.last)
                        }, destinationDirectory: place),
                origin: .undo)
        }
    }

    /// What has to be there for this direction.
    func needs(_ direction: UndoDirection) -> UndoNeeds {
        let pairs = changes.map { direction == .undo ? ($0.to, $0.from) : ($0.from, $0.to) }
        var needs = UndoNeeds(items: pairs.map(\.0))
        for (now, then) in pairs {
            // The system makes the folder of the Trash itself.
            guard let source = now.parent, let target = direction == .redo && kind == .trash ? source : then.parent
            else { continue }
            needs.folders.insert(UndoNeeds.Folders(source: source, target: target))
        }
        return needs
    }
}

extension VFSPath {
    /// Only for the path of an item, which has a name.
    fileprivate var last: FileName { components[components.count - 1] }
}

struct UndoNeeds: Equatable, Sendable {
    struct Folders: Hashable, Sendable {
        let source: VFSPath
        let target: VFSPath
    }

    var items: [VFSPath]
    var folders: Set<Folders> = []

    /// What cannot be read for another reason than that it is missing does not count: the engine finds out.
    func obstacle() async -> UndoObstacle? {
        await withCheckedContinuation { continuation in
            // A volume that does not answer must not block a thread of the concurrency pool.
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: find()) }
        }
    }

    private func find() -> UndoObstacle? {
        var isOneVolume = true
        for pair in folders {
            guard case .success(let target) = Self.device(of: pair.target, followsLink: true) else {
                return .folderIsMissing
            }
            if case .success(let source?) = Self.device(of: pair.source, followsLink: true), let target {
                isOneVolume = isOneVolume && source == target
            }
        }
        let isThere = items.contains { item in
            if case .success = Self.device(of: item, followsLink: false) { true } else { false }
        }
        return !isThere ? .itemsAreMissing : isOneVolume ? nil : .needsOneVolume
    }

    private struct Missing: Error {}

    /// nil when it cannot be read.
    private static func device(of path: VFSPath, followsLink: Bool) -> Result<dev_t?, Missing> {
        var status = stat()
        let error = fileURL(path)?.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return EINVAL }
            return fstatat(AT_FDCWD, path, &status, followsLink ? 0 : AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
        }
        return switch error {
        case 0: .success(status.st_dev)
        case ENOENT, ENOTDIR: .failure(Missing())
        default: .success(nil)
        }
    }
}
