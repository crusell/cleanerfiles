import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend

/// Of `testing.md` section 8.1. A fault test must not wait for the limits of the app.
let faultLimits = FTPTimeLimits(
    connect: FaultTimeouts.connect, login: FaultTimeouts.connect, reply: FaultTimeouts.reply,
    keepAlive: FaultTimeouts.keepAliveInterval, dataStall: FaultTimeouts.dataStall, abort: FaultTimeouts.reply)

typealias FTPAccount = (name: String, password: String)

/// A server behind toxiproxy, whose control port and passive ports have a proxy each.
struct FaultedServer: Sendable, CustomTestStringConvertible {
    let server: TestServer
    /// Of the compose stack.
    let service: String
    /// The name of the proxy.
    let control: String
    /// The names of the four passive proxies.
    let data: [String]
    var secure: ConnectionProtocol = .ftp

    /// Plain FTP.
    static let main = FaultedServer(
        server: .ftpMain, service: "vsftpd-tls12", control: "vsftpd-tls12",
        data: (21100...21103).map { "vsftpd-tls12-\($0)" })
    /// The same server with TLS 1.2.
    static let mainTLS = {
        var server = main
        server.secure = .ftpsExplicit
        return server
    }()
    static let sftpgo = FaultedServer(
        server: .ftpSFTPGo, service: "sftpgo", control: "sftpgo-ftp", data: (21190...21193).map { "sftpgo-ftp-\($0)" })

    var testDescription: String { "\(service), \(secure.rawValue)" }

    func addToData(_ toxic: Toxic) async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        for proxy in data { try await toxiproxy.add(toxic, to: proxy) }
    }

    func addToControl(_ toxic: Toxic) async throws {
        try await #require(Toxiproxy.current).add(toxic, to: control)
    }

    func connect(
        user: FTPAccount? = nil, limits: FTPTimeLimits = faultLimits, reusesTLSSession: Bool = true,
        id: FileSystemID = .connection(UUID())
    ) async throws -> FTPFileSystem {
        try await fileSystem(
            server, secure: secure, id: id, reusesTLSSession: reusesTLSSession, user: user, limits: limits)
    }

    /// Runs `body` with a session of its own and the limits of the app.
    func outside(user: FTPAccount? = nil, _ body: (FTPFileSystem) async throws -> Void) async throws {
        let files = try await connect(user: user, limits: FTPTimeLimits())
        try await withCleanup {
            try await body(files)
        } cleanup: {
            await files.disconnect()
        }
    }
}

/// A file system with short limits, and a new folder in `parent` of the home of the test user, or in the home of `user`.
/// The cleanup resets toxiproxy and removes the folder over a session of its own with normal limits.
func withFaultFolder(
    on server: FaultedServer, in parent: String = "scratch", user: FTPAccount? = nil,
    _ body: (_ files: FTPFileSystem, _ folder: VFSPath) async throws -> Void
) async throws {
    let files = try await server.connect(user: user)
    let home = path(String(decoding: try #require(files.session.home), as: UTF8.self))
    let folder = try (user == nil ? home.appending(parent) : home).appending("fault-\(UUID().uuidString)")
    try await server.outside(user: user) { try await $0.createDirectory(folder) }
    try await withCleanup {
        try await body(files, folder)
    } cleanup: {
        await files.disconnect()
        try await Toxiproxy.current?.reset()
        try await server.outside(user: user) { try await $0.removeTree(folder) }
    }
}

/// Returns when the server lets the test user log in again, after a restart or a pause.
func waitForServer(_ server: FaultedServer) async throws {
    try await withDeadline(.seconds(60)) {
        while true {
            do {
                return await (try server.connect()).disconnect()
            } catch {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

/// One copy of `f` by the real transfer queue, between memory and a folder on the server.
struct FaultedCopy {
    struct Result {
        let state: JobState
        let pauseReason: JobPauseReason?
        /// What the queue asks the user, and then the copy has not ended.
        let question: ConflictKind?
        /// Of each run of the item that failed.
        let errors: [VFSError]
        /// When each run started, and when each of those that failed ended.
        let starts: [ContinuousClock.Instant]
        let failures: [ContinuousClock.Instant]
        /// How often a run got past another `block` bytes of the source.
        let blocks: Int
    }

    static let block: UInt64 = 256 << 10

    let memory: InMemoryFileSystem
    let ftp: FileSystemID
    let server: FaultedServer
    let folder: VFSPath
    /// nil for `server.connect(id:)`.
    var connect: (@Sendable (FileSystemID) async throws -> FTPFileSystem)?
    /// When the first run opens the file on the server. A fault of the data connections belongs here: earlier it would
    /// meet the listing that looks at the source first.
    var onOpen: @Sendable () async throws -> Void = {}
    /// When the first run has read this much of its source.
    var atBytes: (UInt64, @Sendable () async throws -> Void)?
    /// After a run that failed, before the next one.
    var afterFailure: @Sendable () async throws -> Void = { try await Toxiproxy.current?.reset() }

    /// Copies `f` from the folder to the root of the memory, or the other way.
    func run(fromMemory: Bool, size: UInt64) async throws -> Result {
        let blocks = Recorder<UInt64>()
        let performer = DataPathPerformer(afterFailure: afterFailure)
        var faults = stride(from: Self.block, through: size, by: Int(Self.block)).map { bytes in
            FaultyFileSystem.Fault.hook(.read, atBytes: bytes) { blocks.append(bytes) }
        }
        if let (bytes, action) = atBytes {
            faults.append(
                .hook(.read, atBytes: bytes) {
                    guard performer.starts.values.count == 1 else { return }
                    do { try await action() } catch { Issue.record(error) }
                })
        }
        let server = server
        let sessions = FTPQueueSessions(
            memory: memory, ftp: ftp, connect: connect ?? { try await server.connect(id: $0) }, faults: faults,
            onOpen: { [onOpen] in if performer.starts.values.count == 1 { try await onOpen() } })
        let stored = Location(fileSystem: ftp, path: folder)
        let inMemory = Location(fileSystem: memory.id, path: .root)
        let (source, target) = fromMemory ? (inMemory, stored) : (stored, inMemory)
        let (end, question) = try await copyByTheQueue(
            "f", from: source, to: target, sessions: sessions, performer: performer)
        return Result(
            state: end.state, pauseReason: end.pauseReason, question: question,
            errors: performer.errors.values,
            starts: performer.starts.values, failures: performer.failures.values, blocks: blocks.values.count)
    }

}

/// The data path of the app, which notes each run and may do something before the queue hears of a failure.
struct DataPathPerformer: ItemPerformer {
    var afterFailure: @Sendable () async throws -> Void = {}
    let errors = Recorder<VFSError>()
    /// When each run started, and when each of those that failed ended.
    let starts = Recorder<ContinuousClock.Instant>()
    let failures = Recorder<ContinuousClock.Instant>()
    private let path = DataPath()

    func perform(_ work: ItemWork) async throws -> ItemDetails {
        starts.append(.now)
        do {
            return try await path.perform(work)
        } catch {
            failures.append(.now)
            if let error = error as? VFSError { errors.append(error) }
            try await afterFailure()
            throw error
        }
    }

    func removeMany(
        _ items: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> [JobItemID: VFSError] { try await path.removeMany(items, on: fileSystem) }

    func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await path.discard(item, on: destination)
    }

    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack { try await path.takeBack(item, cycle, on: fileSystem) }
}

/// Transfer sessions and browse sessions of the real queue, each with a control connection of its own.
struct FTPQueueSessions: SessionProvider {
    let memory: InMemoryFileSystem
    let ftp: FileSystemID
    let connect: @Sendable (FileSystemID) async throws -> FTPFileSystem
    var transferSlots = 2
    /// Of both sides in a transfer session.
    var faults: [FaultyFileSystem.Fault] = []
    /// When a file on the server is opened.
    var onOpen: @Sendable () async throws -> Void = {}

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        SessionStatus(
            isConnected: true, transferSlots: transferSlots, canResumeRead: true, canResumeWrite: true,
            canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        fileSystem == memory.id ? memory : try await connect(ftp)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        if fileSystem == memory.id {
            return TransferSession(fileSystem: FaultyFileSystem(memory, faults: faults)) {}
        }
        let session = try await connect(ftp)
        // The delay is no time but the call of `onOpen`.
        let opening: [FaultyFileSystem.Fault] = [.delay(.openRead, by: .zero), .delay(.openWrite, by: .zero)]
        let files = FaultyFileSystem(session, faults: faults + opening) { _ in try await onOpen() }
        return TransferSession(fileSystem: files) { await session.disconnect() }
    }
}

/// Copies `item` from one folder to another by the real queue. Returns the job when it has ended, is paused or asks.
func copyByTheQueue(
    _ item: String, from source: Location, to folder: Location, sessions: FTPQueueSessions,
    performer: DataPathPerformer, onEvent: (@Sendable (EngineEvent) -> Void)? = nil
) async throws -> (job: Job, question: ConflictKind?) {
    let jobs = Recorder<Job>()
    let questions = Recorder<ConflictKind>()
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: journal) }
    let queue = try await TransferQueue.open(
        directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: sessions,
        settings: EngineSettings(), clock: .system, performer: performer,
        retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) }),
        onJobChange: { jobs.append($0) }, onConflict: { questions.append($0.kind) }, onEvent: onEvent)
    let file = Location(fileSystem: source.fileSystem, path: try source.path.appending(item))
    try await queue.submit(
        JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: folder)))
    try await withDeadline(.seconds(90)) {
        while questions.values.isEmpty, !jobs.values.contains(where: { $0.state.isTerminal || $0.state == .paused }) {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    return (try #require(jobs.values.last), questions.values.first)
}
