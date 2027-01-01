import EngineProtocol
import Foundation
import VFS

/// What the rename of one item has to know of the others of its batch. `RenamePlan` says it.
package struct RenameTurn: Sendable, Equatable {
    /// What became of the item that holds the new name.
    package enum Holder: Sendable, Equatable {
        /// It has left the name, or there is none.
        case gone
        /// It still has the name. Only the item that `breaksCycle` runs then.
        case waiting
        /// It has failed, and can still have the name.
        case failed
    }

    package var holder = Holder.gone
    /// The one of its cycle that goes through a temporary name.
    package var breaksCycle = false
    /// Two new names of the batch differ only in case.
    package var namesCollide = false

    package init() {}
}

/// Where a file with a temporary name is after `RenameBatch.takeBack`.
package enum ParkedFile: Sendable, Equatable {
    /// Under its old name, or the new one.
    case isBack
    /// Still under the temporary name.
    case stays
    /// Not under the temporary name, so there was nothing to take back.
    case isGone
}

/// What `RenameBatch.takeBack` has done.
package struct TakenBack: Sendable, Equatable {
    package var file: ParkedFile
    /// Those of the cycle that have their old names, also if they had them before.
    package var cycle: Set<JobItemID> = []

    package init(_ file: ParkedFile) { self.file = file }
}

/// One item of a batch rename (transfers.md section 20.3).
///
/// No rename here replaces anything. The journal has the temporary name before the file gets it, so that a later run finds
/// the file under one of its three names.
struct RenameBatch {
    private let work: ItemWork
    private let fileSystem: any FileSystem
    private let from: VFSPath
    private let to: VFSPath
    private var details: ItemDetails

    /// The step of the result stays `renamedToTemp` if the item has to wait for the rest of its cycle.
    static func perform(_ work: ItemWork) async throws -> ItemDetails {
        let (fileSystem, from) = try work.requiredSource
        var rename = RenameBatch(
            work: work, fileSystem: fileSystem, from: from, to: try work.requiredDestination.path,
            details: ItemDetails(work.item))
        try await rename.run()
        rename.details.wasServerSide = true
        return rename.details
    }

    private var turn: RenameTurn { work.renameTurn }

    private mutating func run() async throws {
        if details.step == .renamedToTemp, try await !findParked() { return }
        let isParked = details.step == .renamedToTemp
        // Every item finds the same, so nothing is renamed.
        if turn.namesCollide, !isParked, try await !isCaseSensitive() { throw VFSError.newNamesCollide }
        switch turn.holder {
        case .failed:
            // Perhaps the plan took a similar name for the same.
            if try await fileSystem.entryIfPresent(at: to) != nil { throw VFSError.blockedByEarlierFailure }
        case .waiting:
            if !isParked { try await park() }
            return
        case .gone: break
        }
        if !isParked {
            let hadSnapshot = details.sourceSnapshot != nil
            if try await work.hasRenamed(&details) { return }
            if try await renameDirectly() { return }
            // Without an earlier snapshot, this one is from the look that `hasRenamed` has just taken.
            try await park(hasLooked: !hadSnapshot && details.sourceSnapshot != nil)
        }
        try await fileSystem.rename(try parkedPath(), to: to, overwrite: false)
        details.forgetTemporaryName()
    }

    /// All items of a batch are in one folder, so one of each run asks.
    private func isCaseSensitive() async throws -> Bool {
        if let known = work.control.isCaseSensitive { return known }
        let isCaseSensitive = try await fileSystem.capabilities(at: from.parent ?? from).caseSensitive
        work.control.isCaseSensitive = isCaseSensitive
        return isCaseSensitive
    }

    /// False if the item needs a temporary name, because its old and its new name can be one to the file system.
    private func renameDirectly() async throws -> Bool {
        guard let old = from.components.last, let new = to.components.last, old != new,
            FoldedName(old) == FoldedName(new)
        else {
            try await fileSystem.rename(from, to: to, overwrite: false)
            return true
        }
        // macOS says that it has changed the Unicode form of a name, and does not do it everywhere.
        if old.isEquivalent(to: new) { return false }
        do {
            try await fileSystem.rename(from, to: to, overwrite: false)
            return true
        } catch VFSError.alreadyExists {
            // Perhaps by the file itself. If not, the second rename is refused, and the file goes back.
            return false
        }
    }

    // MARK: The temporary name

    private func parkedPath() throws -> VFSPath { try Self.parkedPath(of: details.tempName, from) }

    private static func parkedPath(of name: FileName?, _ from: VFSPath) throws -> VFSPath {
        guard let name else { throw VFSError.itemIncomplete }
        return try (from.parent ?? from).appending(name)
    }

    /// `hasLooked` says that the snapshot is of the file as it is now.
    private mutating func park(hasLooked: Bool = false) async throws {
        if !hasLooked {
            guard let source = try await fileSystem.entryIfPresent(at: from) else { throw VFSError.notFound(from) }
            details.sourceSnapshot = Snapshot(source)
        }
        details.tempName = try await freeName()
        details.step = .renamedToTemp
        try await work.save(details)
        do {
            try await fileSystem.rename(from, to: try parkedPath(), overwrite: false)
        } catch {
            if !Publication.leavesStateUnknown(error) {
                details.forgetTemporaryName()
                // The error of the rename says more than that of a journal that cannot be written.
                try? await work.save(details)
            }
            throw error
        }
    }

    /// The id of the item makes the name unique among those of the engine.
    private func freeName() async throws -> FileName {
        let job = work.item.item.jobID.uuidString.prefix(8).lowercased()
        let name = "\(FileName.renamePrefix)\(job)-\(work.item.item.id)"
        for attempt in 1...100 {
            let name = FileName(raw: Data((attempt == 1 ? name : "\(name)-\(attempt)").utf8))
            if try await fileSystem.entryIfPresent(at: Self.parkedPath(of: name, from)) == nil { return name }
        }
        throw VFSError.alreadyExists(try Self.parkedPath(of: FileName(raw: Data(name.utf8)), from))
    }

    /// The journal has a temporary name, and the file need not have it: the last run can have ended before the rename to
    /// it, or after the one to the new name. False if the item is done. If the file still has its old name, the step is
    /// `none` afterwards.
    private mutating func findParked() async throws -> Bool {
        let parked = try parkedPath()
        // By then another file of the cycle has the old name.
        let isOldNameReused = turn.breaksCycle && turn.holder != .waiting
        let entry = try await fileSystem.entryIfPresent(at: parked)
        let original = isOldNameReused ? nil : try await fileSystem.entryIfPresent(at: from)
        if let entry {
            if original != nil, !isSource(entry) { throw VFSError.alreadyExists(parked) }
            return true
        }
        if original != nil {
            details.forgetTemporaryName()
            try await work.save(details)
            return true
        }
        guard turn.holder == .gone, try await work.isRenamed(details) else { throw VFSError.notFound(parked) }
        details.forgetTemporaryName()
        return false
    }

    private func isSource(_ entry: Entry) -> Bool {
        details.sourceSnapshot?.hasSizeAndDate(of: entry) ?? false
    }

    // MARK: Going back

    /// For an item that has failed or was cancelled, and that can have left its file under the temporary name. `cycle` are
    /// the others of a cycle that is taken back with it, each before the one that waited for it.
    static func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack {
        var result = TakenBack(.isGone)
        guard item.holdsTemporaryName, let from = item.item.source?.path else { return result }
        let parked = try parkedPath(of: item.tempName, from)
        guard try await fileSystem.entryIfPresent(at: parked) != nil else {
            // It is the last to go back, so an earlier clean-up that was cut short has taken all of them back.
            if !cycle.isEmpty, let snapshot = item.sourceSnapshot,
                let entry = try await fileSystem.entryIfPresent(at: from), snapshot.hasSizeAndDate(of: entry)
            {
                result.cycle = Set(cycle.map(\.item.id))
            }
            return result
        }
        // One name of the cycle is free: the old one of the last item that was renamed. When that item is back, the old name
        // of the one before it is free.
        for other in cycle {
            guard let old = other.item.source?.path, let new = other.target?.path, let snapshot = other.sourceSnapshot
            else { continue }
            if let entry = try await fileSystem.entryIfPresent(at: old) {
                if snapshot.hasSizeAndDate(of: entry) { result.cycle.insert(other.item.id) }
                continue
            }
            guard let renamed = try await fileSystem.entryIfPresent(at: new), snapshot.hasSizeAndDate(of: renamed)
            else { continue }
            try await fileSystem.rename(new, to: old, overwrite: false)
            result.cycle.insert(other.item.id)
        }
        // Another one of the cycle can have the old name for good, for example because the server gave it a new date. An
        // item that has not ended has just been refused its new name.
        for name in item.item.state.isTerminal ? [from, item.target?.path ?? from] : [from] {
            do {
                try await fileSystem.rename(parked, to: name, overwrite: false)
                result.file = .isBack
                return result
            } catch VFSError.alreadyExists { continue }
        }
        result.file = .stays
        return result
    }
}

extension ItemDetails {
    mutating func forgetTemporaryName() {
        tempName = nil
        step = .none
        warnings.removeAll { $0 == ItemWarning.keptTemporaryName }
    }
}
