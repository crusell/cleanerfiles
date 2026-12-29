import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

// What the suites share that run the real queue with `DataPath` on file systems in memory.

/// What a tree holds at one path.
enum Node: Equatable, Sendable {
    case directory
    case file(Data)
    case link(String)
    case unreadable
}

extension FileSystem {
    /// Everything below `text`, by the path from there. Links are not followed.
    func tree(_ text: String = "") async throws -> [String: Node] {
        var result: [String: Node] = [:]
        try await add(path(text), "", to: &result)
        return result
    }

    private func add(_ directory: VFSPath, _ prefix: String, to result: inout [String: Node]) async throws {
        for entry in try await entries(directory) {
            let path = try directory.appending(entry.name)
            let name = prefix + entry.name.display
            result[name] = try await node(at: path)
            if entry.kind == .directory { try await add(path, name + "/", to: &result) }
        }
    }

    func node(at path: VFSPath) async throws -> Node {
        let entry = try await stat(path, followSymlinks: false)
        switch entry.kind {
        case .directory: return .directory
        case .symlink: return .link(entry.symlinkTarget ?? "")
        case .file, .other:
            do { return .file(try await readAll(path)) } catch VFSError.permissionDenied { return .unreadable }
        }
    }

    /// Makes what `tree` describes. The root has to have the folders that are not in it.
    func make(_ tree: [String: Node]) async throws {
        // A folder sorts before what is in it.
        for (text, node) in tree.sorted(by: { $0.key < $1.key }) {
            switch node {
            case .directory: try await createDirectory(path(text))
            case .file(let data): try await put(data, at: text)
            case .link(let target): try await createSymlink(at: path(text), target: target)
            case .unreadable: preconditionFailure("Not made from a tree")
            }
        }
    }
}

extension VFSPath {
    /// Without the slash of the root.
    var text: String { components.map(\.display).joined(separator: "/") }
}

/// `fileSystem` with the dates of `date`, which `InMemoryFileSystem` cannot be made to have: it always knows the zone,
/// and does not date links. Only `stat` says them, which is what a conflict is judged by.
func dated(
    _ fileSystem: any FileSystem, _ date: @escaping @Sendable (VFSPath) -> Timestamp?
) -> RecordingFileSystem {
    var result = RecordingFileSystem(fileSystem)
    result.stated = { path, entry in entry.dated(date(path)) }
    return result
}

extension Entry {
    func dated(_ modified: Timestamp?) -> Entry {
        Entry(
            name: name, kind: kind, size: size, modified: modified, created: created, permissions: permissions,
            symlinkTarget: symlinkTarget, isHidden: isHidden, backendSpecific: backendSpecific)
    }
}

/// `tree` in a folder.
func under(_ folder: String, _ tree: [String: Node]) -> [String: Node] {
    tree.reduce(into: [folder: .directory]) { $0["\(folder)/\($1.key)"] = $1.value }
}

func isMarker(_ path: VFSPath?) -> Bool {
    path?.components.last?.display.hasSuffix(".cfmmark") == true
}

/// True the first time only, for a failure that does not come back.
final class Once: Sendable {
    private let used = Mutex(false)

    func first() -> Bool {
        used.withLock {
            defer { $0 = true }
            return !$0
        }
    }
}

/// Holds a call until the test opens it. A cancelled task goes on.
struct Gate: Sendable {
    private let isReached = Watched(false)
    private let isOpen = Watched(false)

    func pass() async {
        isReached.update { $0 = true }
        await isOpen.wait { $0 }
    }

    func reached() async { await isReached.wait { $0 } }
    func open() { isOpen.update { $0 = true } }
}

extension TransferQueue {
    func listerWaitsForDecision(_ job: JobID) -> Bool {
        active[job]?.lister == nil && active[job]?.expansion?.waitsForDecision == true
    }
}

/// As the pool will have to: `canRemoveMany` comes from the capabilities of the very file system that is served.
func setStatus(of fileSystem: any FileSystem, isConnected: Bool = true, in sessions: FakeSessions) async throws {
    sessions.setStatus(
        of: fileSystem.id, isConnected: isConnected, slots: fileSystem.id == .local ? nil : 4,
        canRemoveMany: try await fileSystem.capabilities(at: .root).bulkRemove)
}

/// Runs `body` with a queue on a new journal that performs its items with `DataPath` on `fileSystems`.
func withDataPath(
    _ fileSystems: any FileSystem..., runningItems: Int = 4, _ body: (TestQueue) async throws -> Void
) async throws {
    let sessions = FakeSessions(fileSystems)
    for fileSystem in fileSystems { try await setStatus(of: fileSystem, in: sessions) }
    // The fake performer has no part in this.
    try await withQueue(runningItems: runningItems, sessions: sessions, itemPerformer: DataPath(), body)
}

typealias Ended = (job: Job, items: [TransferItem])

extension TestQueue {
    /// The job and its items as the journal has them when nothing is left to do.
    func run(_ operation: JobSpec.Operation, policy: ConflictPolicy = .ask) async throws -> Ended {
        let id = try await queue.submit(JobSpec(operation: operation, conflictPolicy: policy))
        return try await ended(id)
    }

    /// The same for a job that was submitted before, and waits for no answer any more.
    func ended(_ id: JobID) async throws -> Ended {
        let job = try await end(of: id)
        #expect(await queue.wait { $0.isEmpty })
        return (job, try await queue.items(of: id))
    }

    /// Returns when the job has ended or waits for an answer, with nothing running.
    func settled(_ id: JobID) async throws -> [TransferItem] {
        let items = try await items(of: id) { items in
            items.contains { $0.item.state == .needsDecision }
                || !items.isEmpty && items.allSatisfy { $0.item.state.isTerminal }
        }
        guard items.contains(where: { $0.item.state == .needsDecision }) else { return try await ended(id).items }
        #expect(await queue.wait { $0.runs.isEmpty })
        return try await queue.items(of: id)
    }
}
