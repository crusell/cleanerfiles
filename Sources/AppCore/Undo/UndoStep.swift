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
        /// What the item is, as another can have its path later. Undo and redo of a step stay on one volume, where a
        /// file keeps its number.
        var number: FileNumber?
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
    private var undone: [Change] = [] { didSet { needs = [:] } }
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
    func redone(by job: JobID, _ items: [JobItem], _ numbers: [VFSPath: FileNumber]) {
        (self.job, undone) = (job, [])
        changes = Self.changes(spec.operation, items, numbers)
    }

    /// These items no longer exist, so neither direction can have them.
    func forget(_ gone: Set<VFSPath>, _ direction: UndoDirection) {
        switch direction {
        case .undo: changes.removeAll { gone.contains($0.to) }
        case .redo: undone.removeAll { gone.contains($0.from) }
        }
    }

    /// These items have gone back. One that no longer exists never will, and is forgotten.
    func takeBack(_ items: [JobItem], _ numbers: [VFSPath: FileNumber]) {
        var (back, lost): ([VFSPath: VFSPath?], Set<VFSPath>) = ([:], [])
        for item in items {
            guard let path = item.source?.path else { continue }
            if item.state == .done {
                let isMerged = item.conflict?.decision == .merge
                back[path] = .some(isMerged ? nil : item.place)
            }
            if item.state == .failed, item.lastError == .notFound(path) { lost.insert(path) }
        }
        // Under another name, or in a folder that was there, redo would take something else.
        undone += changes.filter { back[$0.to] == .some($0.from) }
            .map { Change(from: $0.from, to: $0.to, number: numbers[$0.from]) }
        changes.removeAll { back.keys.contains($0.to) || lost.contains($0.to) }
    }

    func isEmpty(_ direction: UndoDirection) -> Bool { direction == .undo ? changes.isEmpty : undone.isEmpty }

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
    static func changes(
        _ operation: JobSpec.Operation, _ items: [JobItem], _ numbers: [VFSPath: FileNumber]
    ) -> [Change] {
        let named: Set<Location>? =
            if case .move(let sources, _) = operation { Set(sources.map(\.location)) } else { nil }
        return items.compactMap { item in
            guard item.state == .done, item.conflict?.decision != .merge, let source = item.source,
                named?.contains(source) != false, let to = item.place
            else { return nil }
            return Change(from: source.path, to: to, number: numbers[to])
        }
    }

    /// Without the items that are missing.
    func specs(_ direction: UndoDirection, without missing: Set<VFSPath>) -> [JobSpec] {
        switch direction {
        case .undo:
            groups.now.compactMap { group in
                let changes = group.changes.filter { !missing.contains($0.to) }
                guard !changes.isEmpty else { return nil }
                return JobSpec(
                    operation: reverse(changes, in: Location(fileSystem: .local, path: group.folder)), origin: .undo)
            }
        case .redo: [again(undone.filter { !missing.contains($0.from) })]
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
    private func again(_ undone: [Change]) -> JobSpec {
        let paths = Set(undone.map(\.from))
        var spec = spec
        // What was replaced without a question the first time need not be what is there now.
        spec.conflictPolicy = .ask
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
            ? groups.now.flatMap(\.changes).map { ($0.to, $0.from, $0.number) }
            : undone.map { ($0.from, $0.to, $0.number) }
        var new = UndoNeeds(items: pairs.map { UndoNeeds.Item(path: $0.0, number: $0.2) })
        for (now, then, _) in pairs {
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

extension JobItem {
    /// Where the item is after the job, as far as known.
    var place: VFSPath? { resultPath ?? destination?.path }
}

/// Tells a file from another that has its path later.
struct FileNumber: Hashable, Sendable {
    let device: dev_t
    /// nil on a volume whose numbers do not last: exFAT, for example, gives an empty file another whenever it changes.
    let inode: ino_t?

    /// Those of these items that can be read. Does not follow links.
    static func read(_ paths: [VFSPath]) async -> [VFSPath: FileNumber] {
        await offMain {
            var numbers: [VFSPath: FileNumber] = [:]
            var areLasting: [dev_t: Bool] = [:]
            for path in paths {
                guard case .success(let number?) = find(path, followsLink: false) else { continue }
                let isLasting = areLasting[number.device] ?? isNamedByNumbers(path)
                areLasting[number.device] = isLasting
                numbers[path] = isLasting ? number : FileNumber(device: number.device, inode: nil)
            }
            return numbers
        }
    }

    /// Whether the volume lets an item be named by its numbers.
    private static func isNamedByNumbers(_ path: VFSPath) -> Bool {
        var volume = statfs()
        // The path itself can be a link to another volume.
        let result = path.parent.flatMap(fileURL)?.withUnsafeFileSystemRepresentation { $0.map { statfs($0, &volume) } }
        return result == 0 && Int32(bitPattern: volume.f_flags) & MNT_DOVOLFS != 0
    }

    struct Missing: Error {}

    /// nil when it cannot be read.
    fileprivate static func find(_ path: VFSPath, followsLink: Bool) -> Result<FileNumber?, Missing> {
        var status = stat()
        let error = fileURL(path)?.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return EINVAL }
            return fstatat(AT_FDCWD, path, &status, followsLink ? 0 : AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
        }
        return switch error {
        case 0: .success(FileNumber(device: status.st_dev, inode: status.st_ino))
        case ENOENT, ENOTDIR: .failure(Missing())
        default: .success(nil)
        }
    }

    /// A volume that does not answer must not block a thread of the concurrency pool.
    fileprivate static func offMain<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: body()) }
        }
    }
}

/// What the disk says about the needs of a step.
struct UndoFinding: Equatable, Sendable {
    /// These items are not there. Another one can have the path.
    var missing: Set<VFSPath> = []
    /// Those of them that will not come back.
    var gone: Set<VFSPath> = []
    var obstacle: UndoObstacle?
}

struct UndoNeeds: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let path: VFSPath
        /// nil when it could not be read.
        var number: FileNumber?
    }

    struct Folders: Hashable, Sendable {
        let source: VFSPath
        let target: VFSPath
    }

    var items: [Item]
    var folders: Set<Folders> = []

    /// What cannot be read for another reason than that it is missing does not count: the engine finds out.
    func look() async -> UndoFinding { await FileNumber.offMain { find() } }

    private func find() -> UndoFinding {
        var finding = UndoFinding()
        for item in items {
            let state = Self.state(of: item)
            if state != .there { finding.missing.insert(item.path) }
            if state == .gone { finding.gone.insert(item.path) }
        }
        finding.obstacle = obstacle(isThere: items.contains { !finding.missing.contains($0.path) })
        return finding
    }

    private func obstacle(isThere: Bool) -> UndoObstacle? {
        var isOneVolume = true
        for pair in folders {
            guard case .success(let target) = FileNumber.find(pair.target, followsLink: true) else {
                return .folderIsMissing
            }
            if case .success(let source?) = FileNumber.find(pair.source, followsLink: true), let target {
                isOneVolume = isOneVolume && source.device == target.device
            }
        }
        return !isThere ? .itemsAreMissing : isOneVolume ? nil : .needsOneVolume
    }

    private enum State {
        case there, gone
        /// Its folder or its volume is not there, and can come back.
        case away
    }

    private static func state(of item: Item) -> State {
        switch FileNumber.find(item.path, followsLink: false) {
        case .success(let found):
            guard let found, let number = item.number, let inode = number.inode, found.inode != inode else {
                return .there
            }
            // A volume can have another device number when it comes back, and another volume can be in its place.
            return found.device == number.device ? .gone : .away
        case .failure:
            guard let folder = item.path.parent,
                case .success(let found?) = FileNumber.find(folder, followsLink: true)
            else { return .away }
            return item.number.map { $0.device == found.device } ?? true ? .gone : .away
        }
    }
}
