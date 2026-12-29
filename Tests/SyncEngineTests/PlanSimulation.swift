import EngineProtocol
import Foundation
import InMemoryFS
import SyncEngine
import TestSupport
import Testing
import VFS

/// Applies a plan to two trees in memory, for the property tests. It does only what they need; the real execution is
/// `M4-T03`. What it is asked to do and must not do, it records as an issue and leaves undone.
struct PlanSimulation {
    var left: Side
    var right: Side
    let spec: SyncSpec
    /// The time of a file whose time is not kept, in place of the clock of the server.
    let uploadTime: Timestamp
    /// What the caller knows to be excluded, not asked of the rules under test.
    let isExcluded: @Sendable (FileName) -> Bool
    /// In the text of every issue, such as the seed.
    var context = ""

    func apply(_ entries: [SyncPlanEntry]) async throws {
        for entry in entries where entry.action != .skip { try await apply(entry) }
    }

    private func apply(_ entry: SyncPlanEntry) async throws {
        let names = (left: entry.relativePath, right: entry.rightPath ?? entry.relativePath)
        let both = names.left + names.right
        if both.contains(where: { !$0.isPathComponent }) { return record("asked to leave the roots") }
        if both.contains(where: isExcluded) { return record("asked to act on an excluded entry") }
        if entry.difference == .unreadable || entry.error != nil {
            return record("asked to act on an unreadable entry")
        }
        if entry.reason == PlanReason.containsExcluded.rawValue || entry.reason == PlanReason.nameEncoding.rawValue {
            return record("asked to act on an entry that is held back: \(entry.reason)")
        }
        let leftPath = try VFSPath(components: spec.left.path.components + names.left)
        let rightPath = try VFSPath(components: spec.right.path.components + names.right)
        let replacing = entry.difference == .typeMismatch
        switch entry.action {
        case .skip:
            return
        case .deleteLeft:
            try await delete(leftPath, on: left)
        case .deleteRight:
            try await delete(rightPath, on: right)
        case .copyToRight:
            try await copy(leftPath, on: left, to: rightPath, on: right, replacing: replacing)
        case .copyToLeft:
            try await copy(rightPath, on: right, to: leftPath, on: left, replacing: replacing)
        }
    }

    private func record(_ what: String) {
        Issue.record("\(context): \(what)")
    }

    /// Nil if it is not there.
    private func item(_ path: VFSPath, on side: Side) async throws -> Entry? {
        do {
            return try await side.stat(path, followSymlinks: false)
        } catch VFSError.notFound, VFSError.notADirectory {
            return nil
        }
    }

    private func list(_ directory: VFSPath, on side: Side) async throws -> [Entry] {
        var entries: [Entry] = []
        for try await batch in side.list(directory) { entries += batch }
        return entries
    }

    /// A directory after its contents. Links are removed, never followed.
    private func delete(_ path: VFSPath, on side: Side) async throws {
        guard let found = try await item(path, on: side) else { return }
        if found.kind == .directory {
            let children: [Entry]
            do {
                children = try await list(path, on: side)
            } catch VFSError.permissionDenied {
                return record("asked to delete an unreadable folder")
            }
            for child in children {
                if isExcluded(child.name) {
                    record("asked to delete an excluded entry")
                } else {
                    try await delete(path.appending(child.name), on: side)
                }
            }
            // Something in it was left alone, and recorded.
            guard try await list(path, on: side).isEmpty else { return }
        }
        try await side.remove(path)
    }

    private func copy(
        _ from: VFSPath, on source: Side, to: VFSPath, on destination: Side, replacing: Bool
    ) async throws {
        guard let found = try await item(from, on: source) else { return }
        if replacing { try await delete(to, on: destination) }
        // The directory that it goes into is gone.
        if let parent = to.parent, try await item(parent, on: destination) == nil { return }
        let there = try await item(to, on: destination)
        switch found.kind {
        case .directory:
            if there == nil { try await destination.createDirectory(to) }
            for child in try await list(from, on: source) where !isExcluded(child.name) {
                try await copy(
                    from.appending(child.name), on: source, to: to.appending(child.name), on: destination,
                    replacing: false)
            }
        case .symlink:
            guard destination.capabilities.symlinks, there == nil, let target = found.symlinkTarget else { return }
            try await destination.createSymlink(at: to, target: target)
        case .file:
            try await write(found, at: from, on: source, to: to, on: destination, exists: there != nil)
        case .other:
            return
        }
    }

    private func write(
        _ file: Entry, at from: VFSPath, on source: Side, to: VFSPath, on destination: Side, exists: Bool
    ) async throws {
        let reader = try await source.openRead(from, offset: 0)
        var content = Data()
        while let chunk = try await reader.read(upTo: 1 << 16) { content.append(chunk) }
        await reader.close()
        let sink = try await destination.openWrite(to, options: WriteOptions(mode: exists ? .truncate : .create))
        try await sink.write(content)
        try await sink.finish()

        // The store would leave the time of the wall clock.
        var capabilities = destination.capabilities
        let keepsTimes = spec.preserveModified && (capabilities.setModified || capabilities.setModifiedOnWrite)
        var modified = uploadTime
        if keepsTimes, let time = file.modified {
            // A time without a zone arrives as one that has it.
            modified = Timestamp(seconds: time.seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
        }
        capabilities.setModified = true
        capabilities.readOnly = false
        try await destination.tree.view(capabilities: capabilities)
            .setAttributes(to, AttributeChanges(modified: modified))
    }
}

/// What a tree holds, by the names below its root. The times of directories and links are left out, because the store
/// takes them from the wall clock and the comparison never looks at them.
struct SnapshotItem: Equatable, Sendable {
    var kind: Entry.Kind
    var content = Data()
    var target: String?
    /// Of files only.
    var modified: Timestamp?
}

typealias Snapshot = [[FileName]: SnapshotItem]

func snapshot(_ tree: InMemoryFileSystem) async throws -> Snapshot {
    var result = Snapshot()
    var waiting: [[FileName]] = [[]]
    while let directory = waiting.popLast() {
        for try await batch in tree.list(try VFSPath(components: directory)) {
            for entry in batch {
                let names = directory + [entry.name]
                var item = SnapshotItem(kind: entry.kind, target: entry.symlinkTarget)
                if entry.kind == .directory { waiting.append(names) }
                if entry.kind == .file {
                    item.modified = entry.modified
                    let reader = try await tree.openRead(try VFSPath(components: names), offset: 0)
                    while let chunk = try await reader.read(upTo: 1 << 16) { item.content.append(chunk) }
                    await reader.close()
                }
                result[names] = item
            }
        }
    }
    return result
}
