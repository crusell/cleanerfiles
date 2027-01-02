import EngineProtocol
import VFS

/// The names that the items of one directory were found with. Read once, because each of very many items of a directory
/// can ask. Used only on the queue's actor.
struct SiblingNames {
    /// `folder` is where the name is, if that is not the same for all of them: the items of a sync that are in no
    /// directory of the job can go to very many folders.
    private struct Key: Hashable {
        var folder: ClaimKey?
        var name: FoldedName
    }

    /// How many are read before others get their turn on the actor.
    static let step = 1000

    /// The last item that was read.
    private(set) var last: JobItemID = 0
    private var names: [Key: [(id: JobItemID, name: FileName)]] = [:]

    /// Reads the next ones. False if there are no more.
    mutating func readMore(in directory: JobItemID?, of job: JobID, from journal: Journal) throws -> Bool {
        let found = try journal.destinationNames(in: directory, of: job, after: last, limit: Self.step)
        for (id, name, folder) in found {
            if let name {
                let key = Key(folder: directory == nil ? folder.map(ClaimKey.init) : nil, name: FoldedName(name))
                names[key, default: []].append((id, name))
            }
            last = id
        }
        return found.count == Self.step
    }

    /// Those with another spelling of `name`. `folder` is nil for the items of a directory.
    func spelled(otherwiseThan name: FileName, in folder: Location?) -> [(id: JobItemID, name: FileName)] {
        let key = Key(folder: folder.map(ClaimKey.init), name: FoldedName(name))
        return (names[key] ?? []).filter { $0.name.raw != name.raw }
    }
}

extension TransferQueue {
    /// What `ItemWork.collidesWithSibling` answers, for an item that has found its name taken (transfers.md section
    /// 9.5).
    ///
    /// The first of two such siblings goes ahead, so the later one collides, whatever has become of the first. The
    /// first one collides only if the later one has overtaken it. A sibling that keep both has given another name is in
    /// nobody's way.
    func collidesWithSibling(_ id: JobItemID, of job: JobID, ignoringCase: Bool) async throws -> Bool {
        while true {
            if let haltError { throw haltError }
            guard let record = active[job], let item = record.items[id], !item.item.state.isTerminal else {
                throw CancellationError()
            }
            guard let target = item.target, let name = target.path.components.last else { return false }
            let directory = item.parentItemID
            let folder = directory == nil ? target.parent : nil
            do {
                if try record.siblingNames[directory, default: SiblingNames()].readMore(
                    in: directory, of: job, from: journal)
                {
                    await Task.yield()
                    continue
                }
                let others = record.siblingNames[directory]?.spelled(otherwiseThan: name, in: folder) ?? []
                return try others.contains { other in
                    guard ignoringCase || name.isEquivalent(to: other.name),
                        let sibling = try record.items[other.id] ?? journal.item(other.id)
                    else { return false }
                    // The folders were compared without regard to case too.
                    if !ignoringCase, let folder, sibling.item.destination?.parent?.isEquivalent(to: folder) != true {
                        return false
                    }
                    return sibling.item.resultPath == nil && (other.id < id || sibling.item.state == .done)
                }
            } catch {
                halt(error)
                throw error
            }
        }
    }
}

extension Location {
    /// Nil for a root.
    var parent: Location? { path.parent.map { Location(fileSystem: fileSystem, path: $0) } }

    /// Equal but for the Unicode form.
    fileprivate func isEquivalent(to other: Location) -> Bool {
        let (mine, theirs) = (path.components, other.path.components)
        return fileSystem == other.fileSystem && mine.count == theirs.count
            && zip(mine, theirs).allSatisfy { $0.isEquivalent(to: $1) }
    }
}
