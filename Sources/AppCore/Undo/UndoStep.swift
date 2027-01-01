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
}

/// A job of the user that can be undone (transfers.md section 17). It is on one side of the `UndoManager` at a time.
@MainActor final class UndoStep {
    struct Change: Equatable, Sendable {
        let from: VFSPath
        /// Where the item is after the job.
        let to: VFSPath
    }

    private let spec: JobSpec
    let kind: UndoOffer.Kind
    /// The command that it waits for.
    var side: UndoDirection = .undo
    /// The last job that has done it.
    private(set) var job: JobID
    /// What is done and can be undone.
    private(set) var changes: [Change] { didSet { needs = [:] } }
    /// What was undone and can be done again.
    private var undone: [Change] = []
    var obstacle: UndoObstacle?
    /// What each direction needs, as it takes a look at every item to find out.
    private var needs: [UndoDirection: UndoNeeds] = [:]

    /// The changes are not empty.
    init(_ job: Job, _ kind: UndoOffer.Kind, _ changes: [Change]) {
        (spec, self.job, self.kind, self.changes) = (job.spec, job.id, kind, changes)
    }

    var offer: UndoOffer {
        UndoOffer(kind: kind, count: side == .undo ? changes.count : undone.count, obstacle: obstacle)
    }

    /// Retry has done more of the job.
    func add(_ more: [Change]) { changes += more }

    /// This job has done it again.
    func redone(by job: JobID, _ items: [JobItem]) {
        (self.job, undone) = (job, [])
        changes = Self.changes(spec.operation, items)
    }

    /// These items have gone back. One that no longer exists never will, and is forgotten.
    func takeBack(_ items: [JobItem]) {
        var (back, lost): ([VFSPath: VFSPath?], Set<VFSPath>) = ([:], [])
        for item in items {
            guard let path = item.source?.path else { continue }
            if item.state == .done {
                let isMerged = item.conflict?.decision == .merge
                back[path] = .some(isMerged ? nil : item.resultPath ?? item.destination?.path)
            }
            if item.state == .failed, item.lastError == .notFound(path) { lost.insert(path) }
        }
        // Under another name, or in a folder that was there, redo would take something else.
        undone += changes.filter { back[$0.to] == .some($0.from) }
        changes.removeAll { back.keys.contains($0.to) || lost.contains($0.to) }
    }

    var canBeRedone: Bool { !undone.isEmpty }

    /// nil for a job that cannot be undone: only these three, and only between local folders.
    static func kind(of operation: JobSpec.Operation) -> UndoOffer.Kind? {
        switch operation {
        case .move(let sources, let directory):
            directory.fileSystem == .local && sources.allSatisfy { $0.location.fileSystem == .local } ? .move : nil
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
        switch direction {
        case .undo:
            groups.now.map { group in
                JobSpec(
                    operation: reverse(group.changes, in: Location(fileSystem: .local, path: group.folder)),
                    origin: .undo)
            }
        case .redo: [again]
        }
    }

    /// How many have to wait until the folder that they were in is back, because the same job has taken it too.
    var laterCount: Int { groups.laterCount }

    /// By the folder that the items go back to, in the order of the items.
    private var groups: (now: [(folder: VFSPath, changes: [Change])], laterCount: Int) {
        let taken = Set(changes.map(\.from))
        var byFolder = Dictionary(grouping: changes, by: \.from.parent)
        var (now, laterCount): ([(VFSPath, [Change])], Int) = ([], 0)
        for change in changes {
            guard let folder = change.from.parent, let group = byFolder.removeValue(forKey: folder) else { continue }
            if sequence(first: folder, next: \.parent).contains(where: taken.contains) {
                laterCount += group.count
            } else {
                now.append((folder, group))
            }
        }
        return (now, laterCount)
    }

    /// The original job, without the items that were not undone: something else can have their names by now.
    private var again: JobSpec {
        let paths = Set(undone.map(\.from))
        var spec = spec
        switch spec.operation {
        case .move(let sources, let directory):
            spec.operation = .move(
                sources: sources.filter { paths.contains($0.location.path) }, destinationDirectory: directory)
        case .trash(let targets): spec.operation = .trash(targets: targets.filter { paths.contains($0.path) })
        case .renameBatch(let directory, let renames):
            let names = Set(undone.map(\.from.last))
            spec.operation = .renameBatch(directory: directory, renames: renames.filter { names.contains($0.from) })
        default: break
        }
        return spec
    }

    private func reverse(_ changes: [Change], in folder: Location) -> JobSpec.Operation {
        if kind == .rename {
            return .renameBatch(
                directory: folder, renames: changes.map { RenamePair(from: $0.to.last, to: $0.from.last) })
        }
        let sources = changes.map { change in
            SourceRef(
                location: Location(fileSystem: .local, path: change.to),
                newName: change.to.last == change.from.last ? nil : change.from.last)
        }
        return .move(sources: sources, destinationDirectory: folder)
    }

    /// What has to be there for this direction.
    func needs(_ direction: UndoDirection) -> UndoNeeds {
        if let known = needs[direction] { return known }
        let pairs =
            direction == .undo
            ? groups.now.flatMap(\.changes).map { ($0.to, $0.from) } : undone.map { ($0.from, $0.to) }
        var new = UndoNeeds(items: pairs.map(\.0))
        for (now, then) in pairs {
            // The system makes the folder of the Trash itself.
            guard let source = now.parent, let target = direction == .redo && kind == .trash ? source : then.parent
            else { continue }
            new.folders.insert(UndoNeeds.Folders(source: source, target: target))
        }
        needs[direction] = new
        return new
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
