import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import SFTPBackend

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

/// `sshd-main`, with one login for all the sessions of a test.
struct SFTPSide: Sendable {
    let connection: SFTPTestConnection
    let files: SFTPFileSystem

    static func open() async throws -> SFTPSide {
        let connection = try await SFTPTestConnection.open(to: .sshMain)
        do {
            return SFTPSide(
                connection: connection, files: try await connection.openFileSystem(id: .connection(UUID())))
        } catch {
            try? await connection.close()
            throw error
        }
    }

    var side: TransferSide {
        let (connection, id) = (connection, files.id)
        return TransferSide(
            files: files,
            status: SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) {
            let session = try await connection.openFileSystem(id: id)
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

/// A queue with its journal in `journal`.
struct Transfers {
    private let queue: TransferQueue
    private let ends: Recorder<Job>

    static func open(journal: URL, sides: [TransferSide]) async throws -> Transfers {
        let ends = Recorder<Job>()
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast,
            sessions: TransferSessions(sides: sides), settings: EngineSettings(), clock: .system, performer: DataPath()
        ) { if $0.state.isTerminal { ends.append($0) } }
        return Transfers(queue: queue, ends: ends)
    }

    /// Submits the job and waits for it to complete.
    func run(_ spec: JobSpec) async throws {
        let (ends, id) = (ends, try await queue.submit(spec))
        try await withDeadline(.seconds(20)) {
            while !ends.values.contains(where: { $0.id == id }) { try await Task.sleep(for: .milliseconds(10)) }
        }
        try #require(ends.values.last { $0.id == id }?.state == .completed)
    }
}
