import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend
@testable import TransferEngine

/// Of `testing.md` section 8.1. A fault test must not wait for the limits of the app.
let faultLimits = SFTPTimeLimits(reply: FaultTimeouts.reply, dataStall: FaultTimeouts.dataStall)

let proxy = "sshd-main"
let mebibyte = 1 << 20

func inMemory(_ name: String) throws -> VFSPath { try VFSPath.root.appending(name) }

func addToxic(_ toxic: Toxic) async throws { try await #require(Toxiproxy.current).add(toxic, to: proxy) }

/// Without the faults of the test, on a login of its own.
func onTheServer(_ body: (SFTPFileSystem) async throws -> Void) async throws {
    try await withSFTPFileSystem(on: .sshMain, id: .connection(UUID()), body)
}

/// A new folder on `sshd-main` below `parent` of the login folder. It is removed in the end, when the faults are gone.
func withFaultFolder(in parent: String = "scratch", _ body: (_ folder: VFSPath) async throws -> Void) async throws {
    let name = "fault-\(UUID().uuidString)"
    let made = Recorder<VFSPath>()
    try await onTheServer { files in
        let folder = try files.session.loginFolder.appending(parent).appending(name)
        try await files.createDirectory(folder)
        made.append(folder)
    }
    let folder = try #require(made.values.first)
    try await withCleanup {
        try await body(folder)
    } cleanup: {
        try await removeFaults()
        try await onTheServer { try await $0.removeTree(folder) }
    }
}

func removeFaults() async throws {
    try await ComposeStack().removeFaults()
    try await Toxiproxy.current?.reset()
}

/// A session with the short limits on a login of its own.
func withFaultedSession(_ body: (SFTPFileSystem) async throws -> Void) async throws {
    let connection = try await SFTPTestConnection.open(to: .sshMain)
    try await withCleanup {
        let files = try await SFTPFileSystem.open(
            id: .connection(UUID()), on: CountingProvider(connection: connection), options: SFTPOptions(),
            gaps: SFTPGapRecord(), timeLimits: faultLimits)
        try await withCleanup {
            try await body(files)
        } cleanup: {
            await files.disconnect()
        }
    } cleanup: {
        try await connection.close()
    }
}

/// One copy of `f` by the real transfer queue, between memory and a folder of `sshd-main`. Each transfer session has a
/// login of its own, so the retry after a fault is also a reconnection.
struct FaultedCopy {
    /// What the channel of one transfer session has moved.
    struct Traffic {
        let sent = SentBytes()
        let received = SentBytes()
    }

    struct Result {
        let state: JobState
        /// Of each run of the item that failed.
        let errors: [VFSError]
        let starts: Int
        /// When each run that failed ended.
        let failures: [ContinuousClock.Instant]
        /// Of each transfer session.
        let traffic: [Traffic]
        let progress: [(at: ContinuousClock.Instant, JobProgress)]
        /// Of each file that a transfer session has opened on the server to write.
        let modes: [WriteOptions.Mode?]
    }

    let memory = InMemoryFileSystem()
    let folder: VFSPath
    var limits = faultLimits
    /// One for the connection, as in the engine.
    let gaps = SFTPGapRecord()
    /// See `CountingProvider`. Of the transfer sessions.
    var beforeWrite: @Sendable ([UInt8]) async throws -> Void = { _ in }
    /// When the first run starts, with its session already there.
    var onStart: @Sendable () async throws -> Void = {}
    /// When the first run has read this much of its source.
    var atBytes: (UInt64, @Sendable () async throws -> Void)?
    /// After a run that failed, before the next one.
    var afterFailure: @Sendable () async throws -> Void = removeFaults

    /// Copies `f` from the root of the memory to the folder, or the other way, until the job ends or is paused.
    func run(upload: Bool, within limit: Duration = .seconds(90)) async throws -> Result {
        let id = FileSystemID.connection(UUID())
        let ends = Recorder<Job>()
        let progress = Recorder<(at: ContinuousClock.Instant, JobProgress)>()
        let performer = Performer(onStart: onStart, afterFailure: afterFailure)
        var faults: [FaultyFileSystem.Fault] = []
        if let (bytes, action) = atBytes {
            faults.append(
                .hook(.read, atBytes: bytes) {
                    guard performer.starts.values.count == 1 else { return }
                    do { try await action() } catch { Issue.record(error) }
                })
        }
        let sessions = Sessions(
            memory: memory, id: id, limits: limits, gaps: gaps, beforeWrite: beforeWrite, faults: faults)
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        try await withCleanup {
            let queue = TransferQueue(
                journal: try Journal(directory: journal, engineBuild: "1"), sessions: sessions,
                settings: EngineSettings(), clock: .system, performer: performer,
                retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) }),
                onJobChange: { if $0.state.isTerminal || $0.state == .paused { ends.append($0) } },
                onEvent: { if case .jobProgress(let now) = $0 { progress.append((.now, now)) } })
            try await withCleanup {
                let (near, far) = (
                    Location(fileSystem: memory.id, path: .root), Location(fileSystem: id, path: folder)
                )
                let (source, target) = upload ? (near, far) : (far, near)
                let file = Location(fileSystem: source.fileSystem, path: try source.path.appending("f"))
                try await queue.submit(
                    JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: target)))
                try await withDeadline(limit) {
                    while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                }
            } cleanup: {
                // After a failure it can still be writing.
                _ = await queue.endInOrder()
                await queue.waitUntilStopped()
            }
        } cleanup: {
            try await sessions.close()
        }
        return Result(
            state: try #require(ends.values.first).state, errors: performer.errors.values,
            starts: performer.starts.values.count, failures: performer.failures.values,
            traffic: sessions.traffic.values, progress: progress.values,
            modes: sessions.modes.values)
    }

    private struct Performer: ItemPerformer {
        let onStart: @Sendable () async throws -> Void
        let afterFailure: @Sendable () async throws -> Void
        let errors = Recorder<VFSError>()
        let starts = Recorder<ContinuousClock.Instant>()
        let failures = Recorder<ContinuousClock.Instant>()
        private let path = DataPath()

        func perform(_ work: ItemWork) async throws -> ItemDetails {
            starts.append(.now)
            if starts.values.count == 1 { try await onStart() }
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
    }

    private struct Sessions: SessionProvider {
        let memory: InMemoryFileSystem
        let id: FileSystemID
        let limits: SFTPTimeLimits
        let gaps: SFTPGapRecord
        let beforeWrite: @Sendable ([UInt8]) async throws -> Void
        let faults: [FaultyFileSystem.Fault]
        let traffic = Recorder<Traffic>()
        let modes = Recorder<WriteOptions.Mode?>()
        private let browsing = Recorder<(SFTPTestConnection, SFTPFileSystem)>()

        func status(of fileSystem: FileSystemID) -> SessionStatus {
            SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
            if fileSystem == memory.id { return memory }
            let session = try await open(nil)
            browsing.append(session)
            return session.files
        }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            if fileSystem == memory.id {
                return TransferSession(fileSystem: FaultyFileSystem(memory, faults: faults)) {}
            }
            let counted = Traffic()
            let (connection, files) = try await open(counted)
            traffic.append(counted)
            var recorded = RecordingFileSystem(files)
            recorded.before = { [modes] in if $0.operation == .openWrite { modes.append($0.mode) } }
            return TransferSession(fileSystem: FaultyFileSystem(recorded, faults: faults)) {
                await files.disconnect()
                do { try await connection.close() } catch { Issue.record(error) }
            }
        }

        func close() async throws {
            for (connection, files) in browsing.values {
                await files.disconnect()
                try await connection.close()
            }
        }

        private func open(_ traffic: Traffic?) async throws -> (connection: SFTPTestConnection, files: SFTPFileSystem) {
            let connection = try await SFTPTestConnection.open(to: .sshMain)
            do {
                var provider = CountingProvider(
                    connection: connection, sent: traffic?.sent, received: traffic?.received)
                if traffic != nil { provider.beforeWrite = beforeWrite }
                let files = try await SFTPFileSystem.open(
                    id: id, on: provider, options: SFTPOptions(), gaps: gaps, timeLimits: limits)
                return (connection, files)
            } catch {
                try await connection.close()
                throw error
            }
        }
    }
}

/// Copies `content` in `folder` and expects a whole copy and nothing else at the destination. `copy` can still be
/// changed before the run.
@discardableResult
func copyWithFault(
    _ content: Data, upload: Bool, in folder: VFSPath, within limit: Duration = .seconds(90),
    _ change: (inout FaultedCopy) -> Void
) async throws -> FaultedCopy.Result {
    var copy = FaultedCopy(folder: folder)
    change(&copy)
    let remote = try folder.appending("f")
    if upload {
        try await copy.memory.writeFile(try inMemory("f"), content)
    } else {
        try await onTheServer { try await $0.writeFile(remote, content) }
    }
    let result = try await copy.run(upload: upload, within: limit)
    try #require(result.state == .completed, "\(result.errors)")
    // Apart, because a failed expectation would print the content.
    if upload {
        try await onTheServer { files in
            let isSame = try await files.readAll(remote) == content
            #expect(isSame)
            #expect(try await files.entries(folder).map(\.name.display) == ["f"])
        }
    } else {
        let isSame = try await copy.memory.readAll(try inMemory("f")) == content
        #expect(isSame)
        #expect(try await copy.memory.entries(.root).map(\.name.display) == ["f"])
    }
    return result
}
