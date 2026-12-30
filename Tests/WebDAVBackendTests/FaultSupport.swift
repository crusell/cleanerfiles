import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import WebDAVBackend

/// Of `testing.md` section 8.1. A fault test must not wait for the limits of the app.
let faultLimits = WebDAVTimeLimits(reply: FaultTimeouts.reply, dataStall: FaultTimeouts.dataStall)

/// What the limits allow a request, plus the second that F06 grants.
let longestWait = FaultTimeouts.reply + .seconds(1)

let proxy = "httpd"

/// A file system on httpd whose root is a new folder, which is removed in the end.
func withFolder(
    in parent: String = "", _ body: (_ files: WebDAVFileSystem, _ folder: String) async throws -> Void
) async throws {
    let name = "fault-\(UUID().uuidString)"
    let outside = try await connect(.davApache, parent)
    defer { outside.disconnect() }
    try await outside.createDirectory(path(name))
    try await withCleanup {
        let files = try await connect(.davApache, "\(parent)\(name)/", id: .connection(UUID()), limits: faultLimits)
        defer { files.disconnect() }
        try await body(files, "\(parent)\(name)/")
    } cleanup: {
        try await Toxiproxy.current?.reset()
        try await outside.removeTree(path(name))
    }
}

/// Runs `body` with a clock beside it.
func measured<Value: Sendable>(_ body: () async throws -> Value) async rethrows -> (Value, Duration) {
    let start = ContinuousClock.now
    let value = try await body()
    return (value, ContinuousClock.now - start)
}

/// One copy by the real transfer queue, between memory and a folder on httpd.
struct FaultedCopy {
    struct Result {
        let state: JobState
        /// Of each run of the item that failed.
        let errors: [VFSError]
        let runs: Int
        /// How often a run got past another `block` bytes of the source.
        let blocks: Int
    }

    static let block: UInt64 = 256 << 10

    let memory: InMemoryFileSystem
    let dav: FileSystemID
    /// On the server.
    let folder: String
    /// When the first run starts, with its session already there.
    var onStart: @Sendable () async throws -> Void = {}
    /// When the first run has read this much of its source.
    var atBytes: (UInt64, @Sendable () async -> Void)?

    /// Copies `name` from the root of one to the root of the other. The toxics go after the first run.
    func run(_ name: String, from source: FileSystemID, size: UInt64) async throws -> Result {
        let ends = Recorder<Job>()
        let blocks = Recorder<UInt64>()
        let performer = Performer(onStart: onStart)
        var faults = stride(from: Self.block, through: size, by: Int(Self.block)).map { bytes in
            FaultyFileSystem.Fault.hook(.read, atBytes: bytes) { blocks.append(bytes) }
        }
        if let (bytes, action) = atBytes {
            faults.append(.hook(.read, atBytes: bytes) { if performer.runs.values.count == 1 { await action() } })
        }
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast,
            sessions: Sessions(memory: memory, dav: dav, folder: folder, faults: faults), settings: EngineSettings(),
            clock: .system, performer: performer
        ) { if $0.state.isTerminal || $0.state == .paused { ends.append($0) } }
        let target = source == dav ? memory.id : dav
        try await queue.submit(
            JobSpec(
                operation: .copy(
                    sources: [SourceRef(location: Location(fileSystem: source, path: path(name)))],
                    destinationDirectory: Location(fileSystem: target, path: .root))))
        try await withDeadline(.seconds(60)) {
            while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        return Result(
            state: try #require(ends.values.first).state, errors: performer.errors.values,
            runs: performer.runs.values.count, blocks: blocks.values.count)
    }

    private struct Performer: ItemPerformer {
        let onStart: @Sendable () async throws -> Void
        let errors = Recorder<VFSError>()
        let runs = Recorder<JobItemID>()
        private let path = DataPath()

        init(onStart: @escaping @Sendable () async throws -> Void) { self.onStart = onStart }

        func perform(_ work: ItemWork) async throws -> ItemDetails {
            runs.append(work.item.item.id)
            let isFirst = runs.values.count == 1
            if isFirst { try await onStart() }
            do { return try await path.perform(work) } catch {
                if let error = error as? VFSError { errors.append(error) }
                if isFirst { try await Toxiproxy.current?.reset() }
                throw error
            }
        }

        func removeMany(
            _ items: [TransferItem], on fileSystem: any FileSystem
        ) async throws -> [JobItemID: VFSError] { try await path.removeMany(items, on: fileSystem) }

        func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
            try await path.discard(item, on: destination)
        }
    }

    private struct Sessions: SessionProvider {
        let memory: InMemoryFileSystem
        let dav: FileSystemID
        let folder: String
        let faults: [FaultyFileSystem.Fault]

        func status(of fileSystem: FileSystemID) -> SessionStatus {
            SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: fileSystem == memory.id,
                canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
            fileSystem == memory.id ? memory : try await connection()
        }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            if fileSystem == memory.id {
                return TransferSession(fileSystem: FaultyFileSystem(memory, faults: faults)) {}
            }
            let session = try await connection()
            return TransferSession(fileSystem: FaultyFileSystem(session, faults: faults)) { session.disconnect() }
        }

        private func connection() async throws -> WebDAVFileSystem {
            try await connect(.davApache, folder, id: dav, limits: faultLimits)
        }
    }
}
