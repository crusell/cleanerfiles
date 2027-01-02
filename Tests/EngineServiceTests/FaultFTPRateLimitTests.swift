import Diagnostics
import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import FTPBackend

/// F17: the server allows no more sessions and answers `421`, at the greeting or after the password. The transcript
/// server plays it, one for each control connection.
@Suite(.serialized, .tags(.fault, .ftp), .faultTier, .timeLimit(.minutes(2)))
struct Fault_FTP_RateLimit {
    enum Refusal: CaseIterable, Sendable {
        case atTheGreeting, afterThePassword

        var script: String {
            let busy = "S: 421 Too many connections\nS: close\n"
            return switch self {
            case .atTheGreeting: busy
            case .afterThePassword: "S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\n" + busy
            }
        }
    }

    @Test(arguments: Refusal.allCases, [0, 2])
    func aRefusedSessionLowersTheLimit(_ refusal: Refusal, standing: Int) async throws {
        // The browse session, the transfer sessions that stand, the one that is refused, and with none of them one more.
        let standingServers = try (0...standing).map { try server("standing-\($0)", Self.login + Self.look) }
        let busy = try server("busy", refusal.script)
        let next = try standing == 0 ? [server("next", Self.login + Self.look)] : []
        let ports = standingServers.map(\.port) + [busy.port] + next.map(\.port)
        let opened = Recorder<Void>()
        let harness = try harness { index in
            opened.append(())
            // A connection too many is refused, and the count below shows it.
            return index < ports.count ? ("127.0.0.1", ports[index]) : ("127.0.0.1", 1)
        }
        let id = FileSystemID.connection(harness.spec.id)

        try await withCleanup {
            try await harness.connect().value
            #expect(harness.status.transferSlots == 4)
            var sessions: [TransferSession] = []
            for _ in 0..<standing { sessions.append(try await harness.pools.openTransferSession(id)) }

            await #expect(throws: VFSError.serverBusy()) { _ = try await harness.pools.openTransferSession(id) }
            try await busy.finish()
            let limit = max(1, standing)
            #expect(harness.status.transferSlots == limit)
            #expect(harness.status.isConnected)

            // With none open one may still be tried, or nothing could ever be transferred.
            while sessions.count < limit { sessions.append(try await harness.pools.openTransferSession(id)) }
            // The pool refuses the next one itself.
            await #expect(throws: VFSError.serverBusy()) { _ = try await harness.pools.openTransferSession(id) }
            #expect(opened.values.count == ports.count)
            #expect(harness.status.transferSlots == limit)

            _ = try await harness.pools.fileSystem(harness.spec.id).stat(.root, followSymlinks: false)
            for session in sessions { _ = try await session.fileSystem.stat(.root, followSymlinks: false) }
            #expect(harness.states == [.connecting, .connected])
            #expect(harness.links == 1)
            #expect(harness.passwordQuestions == 1)
            for session in sessions { await session.close() }
        } cleanup: {
            await harness.close()
        }
        for server in standingServers + next { try await server.finish() }
    }

    /// The real server, with a `421` in the place of the second transfer session.
    @Test(.requires(.ftpMain), .faultReset, .serverEvidence("vsftpd-tls12"))
    func aJobGoesOnWithFewerSessions() async throws {
        let endpoint = try #require(TestEndpoints.ftpMain).split(separator: ":")
        let (host, port) = (String(endpoint[0]), try #require(UInt16(endpoint[1])))
        let busy = try server("busy", Refusal.atTheGreeting.script)
        var spec = ConnectionSpec(protocol: .ftp, host: host)
        spec.port = port
        spec.user = TestEndpoints.user
        // So the two that the job opens at once are the one of the server and the refused one.
        spec.maxTransferSessions = 2
        let password = try #require(TestEndpoints.password)
        let harness = try harness(spec, password: password) { $0 == 2 ? ("127.0.0.1", busy.port) : (host, port) }

        // Beside the pool, so that it takes no part in its sessions.
        let files = FTPFileSystem(
            id: .connection(UUID()),
            session: try await FTPSession.connect(to: spec, needCredential: { _ in Secret(bytes: password.utf8) }))
        let home = try #require(files.session.home).split(separator: UInt8(ascii: "/"))
        let folder = try VFSPath(components: home.map { FileName(raw: Data($0)) })
            .appending("scratch").appending("fault-\(UUID().uuidString)")
        let contents = Dictionary(
            uniqueKeysWithValues: (0..<8).map {
                ("f\($0)", SeededContent(seed: UInt64($0)).bytes(at: 0, count: 20_000))
            })
        for (name, content) in contents { try await harness.local.writeFile(.named(name), content) }

        try await withCleanup {
            try await files.createDirectory(folder)
            try await harness.connect().value
            let run = try await harness.copy(contents.keys.sorted(), to: folder)

            // The refused server has played to its end: the `421` was sent and heard.
            try await busy.finish()
            // Once, for one item. Nothing failed, so that item was tried again.
            #expect(run.refusals == [.serverBusy()])
            #expect(run.failures == [])
            #expect(run.states.last == .completed)
            #expect(!run.states.contains { [.failed, .completedWithErrors, .waitingForConnection].contains($0) })
            #expect(harness.status.transferSlots == 1)
            #expect(harness.states == [.connecting, .connected])
            #expect(harness.passwordQuestions == 1)
            #expect(try await Set(files.entries(folder).map(\.name.display)) == Set(contents.keys))
            for (name, content) in contents {
                #expect(try await files.readAll(folder.appending(name)) == content, "\(name)")
            }
        } cleanup: {
            await harness.close()
            try await files.removeTree(folder)
            await files.disconnect()
        }
    }

    // MARK: Helpers

    /// A first login as the user of `harness`, and what the client then asks.
    private static let login = """
        S: 220 Ready
        C: USER demo
        S: 331 Password
        C: PASS secret
        S: 230 Logged in
        C: FEAT
        S: 502 Unknown command
        C: TYPE I
        S: 200 Binary
        C: SYST
        S: 215 UNIX Type: L8
        C: PWD
        S: 257 "/"

        """
    /// `stat` of the root.
    private static let look = "C: CWD /\nS: 250 OK\n"

    private func server(_ name: String, _ script: String) throws -> TranscriptServer {
        // It waits from now on, also for a session that is opened last.
        try TranscriptServer(Transcript(name: name, text: script), timeout: .seconds(60))
    }

    /// `endpoint` gets the number of the control connection, from 0, which is the browse session.
    private func harness(
        _ spec: ConnectionSpec? = nil, password: String = "secret",
        endpoint: @escaping @Sendable (Int) -> (host: String, port: UInt16)
    ) throws -> FTPFaultHarness {
        var demo = ConnectionSpec(protocol: .ftp, host: "127.0.0.1")
        demo.user = "demo"
        let count = Counter()
        // No time-out is tested here, and the scripts have no `NOOP`.
        let setup = FTPFaultHarness.Setup(
            limits: FTPTimeLimits(keepAlive: .seconds(600)), endpoint: { endpoint(count.next()) })
        let harness = FTPFaultHarness(spec: spec ?? demo, setup: setup)
        harness.answerPasswords(with: password)
        return harness
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)

        func next() -> Int {
            value.withLock {
                defer { $0 += 1 }
                return $0
            }
        }
    }
}
