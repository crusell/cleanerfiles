import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend
@testable import SSHTransport
@testable import TransferEngine

/// One side of a transfer: the session that listings use, what the pool would say of it, and how a transfer gets a
/// session of its own.
struct TransferSide: Sendable {
    let files: any FileSystem
    let status: SessionStatus
    let open: @Sendable () async throws -> TransferSession
}

struct TransferSessions: SessionProvider {
    let sides: [TransferSide]

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        side(fileSystem)?.status
            ?? SessionStatus(
                isConnected: false, transferSlots: 0, canResumeRead: false, canResumeWrite: false, canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        try #require(side(fileSystem)).files
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        try await #require(side(fileSystem)).open()
    }

    private func side(_ fileSystem: FileSystemID) -> TransferSide? {
        sides.first { $0.files.id == fileSystem }
    }
}

/// A test server, `sshd-main` if none is named, with one login for all the sessions of a test.
struct SFTPSide: Sendable {
    let connection: SFTPTestConnection
    let files: SFTPFileSystem

    /// With `root`, the connection writes its files there, so that they can be found if its process is killed.
    static func open(
        to server: TestServer = .sshMain, id: FileSystemID = .connection(UUID()), root: String? = nil
    ) async throws -> SFTPSide {
        let connection = try await SFTPTestConnection.open(to: server, root: root)
        do {
            return SFTPSide(
                connection: connection, files: try await connection.openFileSystem(id: id))
        } catch {
            try? await connection.close()
            throw error
        }
    }

    var side: TransferSide { side(countingInto: nil) }

    /// With `sent`, the channels of the transfer sessions count what they are given for the server.
    /// `clients` gets the process of each of them.
    func side(countingInto sent: SentBytes?, clients: Recorder<pid_t>? = nil) -> TransferSide {
        let (connection, id, gaps) = (connection, files.id, files.gaps)
        return TransferSide(
            files: files,
            status: SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) {
            let session = try await SFTPFileSystem.open(
                id: id, on: CountingProvider(connection: connection, sent: sent, clients: clients),
                options: SFTPOptions(), gaps: gaps)
            return TransferSession(fileSystem: session) { await session.disconnect() }
        }
    }

    /// A folder of the test's own, which is not made here.
    func scratch(_ name: String) throws -> VFSPath {
        try files.session.loginFolder.appending("scratch").appending(name)
    }

    func close() async throws {
        await files.disconnect()
        try await connection.close()
    }
}

/// The bytes that channels were given for the server, or have got from it, requests and data alike.
final class SentBytes: Sendable {
    private let total = Mutex<UInt64>(0)

    var count: UInt64 { total.withLock { $0 } }

    func add(_ bytes: Int) { total.withLock { $0 += UInt64(bytes) } }
}

/// The sftp subsystem of a test connection, which is all that `SFTPFileSystem` asks a provider for.
struct CountingProvider: SSHChannelProvider {
    let connection: SFTPTestConnection
    var sent: SentBytes?
    var received: SentBytes?
    var clients: Recorder<pid_t>?
    /// Runs before the packets of a write are passed on, with the types of the whole ones in it.
    var beforeWrite: @Sendable (_ types: [UInt8]) async throws -> Void = { _ in }

    func openSubsystem(_ name: String) async throws -> any SSHChannel {
        let channel = try await connection.openChannel()
        if let client = channel as? SSHProcessChannel { clients?.append(client.pid) }
        return CountingChannel(channel: channel, sent: sent, received: received, beforeWrite: beforeWrite)
    }

    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws { throw Unused() }
    func openExec(_ command: [UInt8]) async throws -> any SSHChannel { throw Unused() }
    func terminalInvocation() async throws -> [String] { throw Unused() }
    func disconnect() async {}

    private struct Unused: Error {}
}

private struct CountingChannel: SSHChannel {
    let channel: any SSHChannel
    let sent: SentBytes?
    let received: SentBytes?
    let beforeWrite: @Sendable ([UInt8]) async throws -> Void

    func write(_ data: Data) async throws {
        var types: [UInt8] = []
        var rest = data[...]
        // Each has its length in four bytes, and then its type.
        while rest.count >= 5 {
            types.append(rest[rest.startIndex + 4])
            rest = rest.dropFirst(4 + rest.prefix(4).reduce(0) { $0 << 8 | Int($1) })
        }
        try await beforeWrite(types)
        try await channel.write(data)
        sent?.add(data.count)
    }

    func read(upTo count: Int) async throws -> Data? {
        let data = try await channel.read(upTo: count)
        received?.add(data?.count ?? 0)
        return data
    }
    func readError() async -> Data { await channel.readError() }
    func close() async -> Int32 { await channel.close() }
}

/// A queue with its journal in `journal`. When it has ended, another one can be opened with the same journal.
struct Transfers {
    private let queue: TransferQueue
    private let ends: Recorder<Job>

    static func open(journal: URL, sides: [TransferSide]) async throws -> Transfers {
        try await open(journal: journal, sides: sides, performer: DataPath())
    }

    static func open(
        journal: URL, sides: [TransferSide], performer: any ItemPerformer
    ) async throws -> Transfers {
        let ends = Recorder<Job>()
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast,
            sessions: TransferSessions(sides: sides), settings: EngineSettings(), clock: .system, performer: performer
        ) { if $0.state.isTerminal { ends.append($0) } }
        return Transfers(queue: queue, ends: ends)
    }

    /// Submits the job and waits for it to complete.
    func run(_ spec: JobSpec) async throws {
        let id = try await queue.submit(spec)
        let state = try await end(of: id, within: .seconds(20))
        try #require(state == .completed)
    }

    /// Submits the job and does not wait for it.
    func submit(_ spec: JobSpec, id: JobID) async throws { try await queue.submit(spec, id: id) }

    /// Submits a job whose items are known, as that of a sync is, and does not wait for it.
    func submit(_ spec: JobSpec, items: [PlannedItem], sync: SyncSpec) async throws -> JobID {
        try await queue.submit(spec, items: items, sync: sync)
    }

    /// Every item of the job.
    func items(of id: JobID) async throws -> [JobItem] {
        var items: [JobItem] = []
        var page = 0
        while true {
            let next = try await queue.items(of: id, page: page)
            items += next.items
            guard next.hasMore else { return items }
            page += 1
        }
    }

    func jobs() async throws -> [Job] { try await queue.jobs() }
    func pause(_ id: JobID) async throws { try await queue.pause(id) }
    func resume(_ id: JobID) async throws { try await queue.resume(id) }
    func cancel(_ id: JobID) async throws { try await queue.cancel(id) }

    /// Waits for the end of the job, also while something of it is still cleaned up.
    func end(of id: JobID, within limit: Duration) async throws -> JobState {
        try await withDeadline(limit) { [ends] in
            while true {
                if let job = ends.values.first(where: { $0.id == id }) { return job.state }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// Waits until the job has `state`, nothing of it runs any more and nothing of it is cleaned up. Throws if it ends in
    /// another state.
    func wait(for state: JobState, of id: JobID, within limit: Duration) async throws {
        let queue = queue
        try await withDeadline(limit) {
            while true {
                let now = try #require(try await queue.jobs().first { $0.id == id }?.state)
                if now == state, await !queue.isWorking { return }
                if now.isTerminal { try #require(now == state) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Ends the queue in order and waits until it has stopped. What the end in order has returned. Never call it in the
    /// task of a run, for which it waits.
    func end() async -> Bool {
        let isClean = await queue.endInOrder()
        await queue.waitUntilStopped()
        return isClean
    }

    /// Returns when everything that runs has been asked to stop, or when the caller is cancelled.
    func waitUntilStopIsRequested() async {
        while await !queue.stopsEveryRun, !Task.isCancelled { await Task.yield() }
    }
}

extension TransferQueue {
    fileprivate var stopsEveryRun: Bool { runs.allSatisfy { $0.control.stop != nil } }
}
