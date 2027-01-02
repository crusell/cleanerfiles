import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let mebibyte = 1 << 20

/// F16 of `testing.md` section 8.2, with a quota of SFTPGo and a small disk of vsftpd.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .requires(.ftpSFTPGo),
    .faultReset, .serverEvidence("vsftpd-tls12", "sftpgo"))
struct Fault_FTP_DiskFull {
    private static let server = FaultedServer.sftpgo
    private static let quota = 16 * mebibyte
    private static let content = SeededContent(seed: 51).bytes(at: 0, count: 32 * mebibyte)

    /// SFTPGo answers `STOR` with `552 …` if the quota is used up before it.
    @Test func aFullQuotaPausesTheJob() async throws {
        let (result, names) = try await upload(afterFilling: true)
        #expect(result.errors == [.quotaExceeded])
        #expect(result.starts.count == 1)
        #expect(result.state == .paused)
        #expect(result.pauseReason == .destinationFull)
        #expect(names == ["filler"])
    }

    /// If the quota runs out in the middle of a file, SFTPGo 2.8.0 removes the file and hides the reason: `550 Issue
    /// during transfer: network error: error transferring data: … failure`. So it is a refusal like any other
    /// (protocols.md section 6.5), which is not retried either.
    @Test func aQuotaThatRunsOutEndsTheItem() async throws {
        let (result, names) = try await upload(afterFilling: false)
        #expect(result.errors.count == 1)
        guard case .permissionDenied = result.errors.first else {
            Issue.record("another error: \(result.errors)")
            return
        }
        #expect(result.starts.count == 1)
        #expect(result.state == .failed)
        #expect(names == [])
    }

    /// `full` of the home folder has 16 MB. vsftpd 3.0.5 does not report the cause by a code of its own: `451 Failure
    /// writing to local file.` It keeps what it has stored, and so does the queue until the job is removed (transfers.md
    /// section 5). SFTPGo removes the file itself.
    @Test(arguments: [FaultedServer.main, .mainTLS]) func aFullDiskEndsTheItem(server: FaultedServer) async throws {
        try await withFaultFolder(on: server, in: "full") { files, folder in
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), Self.content)
            let result = try await FaultedCopy(memory: memory, ftp: files.id, server: server, folder: folder)
                .run(fromMemory: true, size: UInt64(Self.content.count))
            #expect(result.errors == [.other(domain: "ftp", code: 451, message: "Failure writing to local file.")])
            #expect(result.starts.count == 1)
            #expect(result.state == .failed)
            try await server.outside { outside async throws in
                #expect(try await outside.entries(folder).map(\.name.display) == [".f.cfmpart"])
            }
        }
    }

    private func upload(afterFilling: Bool) async throws -> (FaultedCopy.Result, names: [String]) {
        let results = Recorder<(FaultedCopy.Result, [String])>()
        try await SFTPGoAdmin().withUser(quotaBytes: Int64(Self.quota)) { user in
            let account = (name: user.name, password: user.password)
            try await withFaultFolder(on: Self.server, user: account) { files, folder in
                if afterFilling {
                    try await Self.server.outside(user: account) {
                        try await $0.writeFile(folder.appending("filler"), Self.content.prefix(Self.quota))
                    }
                }
                let memory = InMemoryFileSystem()
                try await memory.writeFile(path("f"), Self.content)
                let copy = FaultedCopy(
                    memory: memory, ftp: files.id, server: Self.server, folder: folder,
                    connect: { try await Self.server.connect(user: account, id: $0) })
                let result = try await copy.run(fromMemory: true, size: UInt64(Self.content.count))
                try await Self.server.outside(user: account) {
                    results.append((result, try await $0.entries(folder).map(\.name.display)))
                }
            }
        }
        return try #require(results.values.first)
    }
}

/// The backend's half of F15: what a new login gives. That the pool stops its reconnection is tested with the pool.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpSFTPGo), .faultReset,
    .serverEvidence("sftpgo"))
struct Fault_FTP_AuthExpiry {
    enum Change: CaseIterable { case password, disabled }

    private static let server = FaultedServer.sftpgo

    @Test(arguments: Change.allCases) func aNewLoginIsRefused(after change: Change) async throws {
        let admin = try await SFTPGoAdmin()
        try await admin.withUser { user in
            let account = (name: user.name, password: user.password)
            let session = try await Self.server.connect(user: account).session
            let newPassword = UUID().uuidString
            switch change {
            case .password: try await admin.setPassword(newPassword, of: user)
            case .disabled: try await admin.setEnabled(false, user)
            }
            // The session that stands goes on until the connection drops.
            try await expectInStep(session)
            let toxiproxy = try #require(Toxiproxy.current)
            try await toxiproxy.setEnabled(false, proxy: Self.server.control)
            try await toxiproxy.setEnabled(true, proxy: Self.server.control)
            await expect(.connectionLost) { try await expectInStep(session) }

            try await session.takeTurn()
            await expectRefusal(of: account) { try await session.reconnect() }
            await session.endTurn()
            await session.disconnect()
            await expectRefusal(of: account) { _ = try await Self.server.connect(user: account) }

            // The change was the only reason.
            if change == .disabled { try await admin.setEnabled(true, user) }
            let password = change == .password ? newPassword : user.password
            await (try Self.server.connect(user: (user.name, password))).disconnect()
        }
    }

    private func expectRefusal(of account: FTPAccount, _ body: () async throws -> Void) async {
        let error = await #expect(throws: VFSError.self) { try await body() }
        guard case .authenticationFailed(let reason) = error else {
            Issue.record("another error: \(String(describing: error))")
            return
        }
        #expect(!reason.isEmpty && !reason.contains(account.password))
        #expect(error?.isRetryable == false)
    }
}

/// F18: both servers have four passive ports, and all of them are taken.
///
/// Two ways take a port until its session gives it back: a transfer that is not read to its end, and an `EPSV` whose port
/// nobody dials. Neither server uses a port again before, also not one whose data connection stands. The fifth request
/// gets (the same for `PASV`):
/// - vsftpd 3.0.5: `500 OOPS: vsf_sysutil_bind`, then `500 OOPS: priv_sock_get_int`, and it closes the control
///   connection. The backend gives `serverBusy`.
/// - SFTPGo 2.8.0: `421 Could not listen for passive connection: could not find any port to listen to`, and it closes the
///   control connection. After the login every `421` is `connectionLost` (protocols.md section 6.5).
///
/// Neither waits. The refused session is lost in both cases, and a new one works once a port is free. vsftpd tries a few
/// ports at random, so it now and then refuses while one of the four is free: whoever takes them all, or waits for a free
/// one, has to ask again with a new session.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .requires(.ftpSFTPGo),
    .faultReset, .serverEvidence("vsftpd-tls12", "sftpgo"))
struct Fault_FTP_PassivePorts {
    enum Hold: CaseIterable { case transfers, unusedPorts }

    /// One server and what the fifth operation gives.
    struct Case: Sendable, CustomTestStringConvertible {
        let server: FaultedServer
        let refusal: VFSError
        var testDescription: String { server.service }
    }

    private struct HeldPort: Sendable {
        let files: FTPFileSystem
        let source: (any ByteSource)?

        func release() async {
            await source?.close()
            await files.disconnect()
        }
    }

    static let cases = [
        Case(server: .main, refusal: .serverBusy()), Case(server: .sftpgo, refusal: .connectionLost),
    ]
    /// More than the buffers on the way hold.
    private static let large = 32 * mebibyte

    @Test(arguments: cases, Hold.allCases)
    func theFifthOperationFailsAtOnce(with server: Case, holding hold: Hold) async throws {
        try await withFaultFolder(on: server.server) { files, folder in
            let file = try folder.appending("f")
            if hold == .transfers {
                try await files.writeFile(file, SeededContent(seed: 52).bytes(at: 0, count: Self.large))
            }
            let held = try await takeEveryPort(of: server.server, hold, file)

            let fifth = try await server.server.connect()
            await expect(server.refusal) {
                try await withDeadline(.seconds(10)) { _ = try await fifth.entries(folder) }
            }
            await fifth.disconnect()
            for port in held {
                if let source = port.source {
                    #expect(try await source.read(upTo: 1)?.count == 1)
                } else {
                    try await expectInStep(port.files.session)
                }
            }

            await held[0].release()
            try await waitForPort(of: server, folder)
            for port in held.dropFirst() { await port.release() }
            // For the cleanup.
            try await waitForPort(of: server, folder)
        }
    }

    @Test(arguments: cases) func aJobGoesOnWhenPortsAreFree(with server: Case) async throws {
        try await withFaultFolder(on: server.server) { files, folder in
            let content = SeededContent(seed: 53).bytes(at: 0, count: mebibyte)
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), content)
            let held = Recorder<HeldPort>()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: server.server, folder: folder,
                onOpen: {
                    for port in try await takeEveryPort(of: server.server, .unusedPorts, folder) { held.append(port) }
                },
                afterFailure: {
                    for port in held.values { await port.release() }
                    try await waitForPort(of: server, folder)
                })
            let result = try await copy.run(fromMemory: true, size: UInt64(content.count))
            #expect(result.state == .completed)
            // Mostly one. A server that has not yet seen the end of a session can refuse once more.
            #expect(!result.errors.isEmpty && result.errors.allSatisfy { $0 == server.refusal })
            try await server.server.outside { outside async throws in
                #expect(try await outside.readAll(folder.appending("f")) == content)
                #expect(try await outside.entries(folder).map(\.name.display) == ["f"])
            }
        }
    }

    private func takeEveryPort(of server: FaultedServer, _ hold: Hold, _ file: VFSPath) async throws -> [HeldPort] {
        let held = Recorder<HeldPort>()
        try await waitUntil {
            let files = try await server.connect(limits: FTPTimeLimits())
            switch hold {
            case .transfers:
                let source: any ByteSource
                do { source = try await files.openRead(file, offset: 0) } catch let error as VFSError
                    where error == .serverBusy() || error == .connectionLost
                {
                    await files.disconnect()
                    return false
                }
                #expect(try await source.read(upTo: 1)?.count == 1)
                held.append(HeldPort(files: files, source: source))
            case .unusedPorts:
                guard try await files.session.command(CommandLine("EPSV")).code == 229 else {
                    await files.disconnect()
                    return false
                }
                held.append(HeldPort(files: files, source: nil))
            }
            return held.values.count == server.data.count
        }
        return held.values
    }

    /// Returns when a listing over a new session works. The server can need a moment to see that a port is free.
    private func waitForPort(of server: Case, _ folder: VFSPath) async throws {
        try await waitUntil {
            let files = try await server.server.connect()
            var refusal: VFSError?
            do { _ = try await files.entries(folder) } catch let error as VFSError { refusal = error }
            await files.disconnect()
            if let refusal, refusal != server.refusal { throw refusal }
            return refusal == nil
        }
    }
}
