import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import FTPBackend

/// The rows of `testing.md` section 8.2 that need the pool: F06 for an idle browse session, the second half of F12, F15
/// and F18.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .requires(.ftpSFTPGo),
    .faultReset, .serverEvidence("vsftpd-tls12", "sftpgo"))
struct Fault_FTP_Pool {
    private static let proxy = "vsftpd-tls12"

    // MARK: F06

    /// The `NOOP` finds the loss. The pool hears of it from the requests only, because `FTPTestLink` does not watch for a
    /// loss. The first one gets the error that has ended the session. That is no `connectionLost`, so the next one opens
    /// a new session, and the state changes when that fails.
    @Test func aSilentServerLeadsToAReconnection() async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        try await withHarness(.ftp(.ftpMain), FTPTestLink.Setup(limits: .fault)) { harness in
            harness.answerPasswords(with: try #require(TestEndpoints.password))
            try await harness.connect().value
            try await harness.look()
            let browse = try #require(harness.sessions.first)

            try await toxiproxy.add(.timeout(.zero, .downstream), to: Self.proxy)
            let silent = ContinuousClock.now
            try await waitUntil { (try? await browse.connection.addresses()) == nil }
            #expect(
                ContinuousClock.now - silent < FaultTimeouts.keepAliveInterval + FaultTimeouts.reply + .seconds(1))

            let request = ContinuousClock.now
            await #expect(throws: VFSError.timedOut) { try await harness.look() }
            await #expect(throws: VFSError.connectionLost) { try await harness.look() }
            #expect(ContinuousClock.now - request < FaultTimeouts.connect + .seconds(1))
            #expect(harness.states == [.connecting, .connected, .reconnecting(attempt: 1)])

            try await toxiproxy.reset()
            try await waitUntil { harness.states.last == .connected }
            try await harness.look()
            #expect(harness.links == 1)
            #expect(harness.questions == 1)
        }
    }

    // MARK: F12

    /// vsftpd closes the control connection after it has refused a data connection for its TLS session. So "the session
    /// stays usable" means that the pool opens another one. The error is the `522` of the server, which does not say that
    /// the session is lost, so the pool gives it out once more, and the next request finds out.
    @Test(arguments: [false, true]) func aRefusalCostsOneSession(ofAListing isListing: Bool) async throws {
        try await withPoolFolder(on: .ftpMain) { folder in
            let file = try folder.appending("f")
            try await outsideThePool(.ftpMain) { try await $0.writeFile(file, Data("content".utf8)) }
            try await withHarnessThatCannotResume { harness in
                let id = FileSystemID.connection(harness.spec.id)
                let refused = try await harness.pools.openTransferSession(id)
                let error = await #expect(throws: VFSError.self) {
                    if isListing {
                        _ = try await refused.fileSystem.entries(folder)
                    } else {
                        _ = try await refused.fileSystem.readAll(file)
                    }
                }
                guard case .other("ftp", 522, _) = error else {
                    Issue.record("another error: \(String(describing: error))")
                    return
                }
                await refused.close()

                let same = try await harness.pools.openTransferSession(id)
                await #expect(throws: VFSError.connectionLost) {
                    _ = try await same.fileSystem.stat(.root, followSymlinks: false)
                }
                await same.close()
                #expect(harness.sessions.count == 2)

                let next = try await harness.pools.openTransferSession(id)
                _ = try await next.fileSystem.stat(.root, followSymlinks: false)
                await next.close()
                #expect(harness.sessions.count == 3)
                try await expectUndisturbed(harness)
            }
        }
    }

    private func withHarnessThatCannotResume(_ body: (FTPPoolHarness) async throws -> Void) async throws {
        let setup = FTPTestLink.Setup(
            limits: FTPTimeLimits(), reusesTLSSession: false, makeTrust: testAuthorityTrust)
        try await withHarness(.ftp(.ftpMain, .ftpsExplicit), setup) { harness in
            harness.answerPasswords(with: try #require(TestEndpoints.password))
            try await harness.connect().value
            try await body(harness)
        }
    }

    // MARK: F15

    /// `isDown`: the loss is noticed while the server cannot be reached, so a reconnection begins. Otherwise the new
    /// session that the pool tries first already meets the refusal.
    @Test(arguments: [true, false]) func aChangedPasswordStopsTheReconnection(isDown: Bool) async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        let admin = try await SFTPGoAdmin()
        try await admin.withUser { user in
            try await withHarness(
                .ftp(.ftpSFTPGo, user: user.name), FTPTestLink.Setup(limits: FTPTimeLimits())
            ) { harness in
                let answering = harness.answerPasswords(with: user.password)
                try await harness.connect().value
                // From here on nobody answers, so a question would also hold up the reconnection.
                answering.cancel()
                await answering.value
                let newPassword = UUID().uuidString
                try await admin.setPassword(newPassword, of: user)
                try await harness.look()

                if isDown {
                    try await harness.loseConnection(at: "sftpgo-ftp")
                    try await toxiproxy.setEnabled(true, proxy: "sftpgo-ftp")
                } else {
                    try await toxiproxy.setEnabled(false, proxy: "sftpgo-ftp")
                    try await toxiproxy.setEnabled(true, proxy: "sftpgo-ftp")
                    await #expect(throws: VFSError.connectionLost) { try await harness.look() }
                }
                try await waitUntil { if case .disconnected = harness.states.last { true } else { false } }
                let states = harness.states
                guard case .disconnected(.failed(.authenticationFailed(let reason))) = states.last else {
                    Issue.record("another end: \(states)")
                    return
                }
                #expect(!reason.isEmpty && !reason.contains(user.password))
                #expect(states.contains(.reconnecting(attempt: 1)) == isDown)
                #expect(harness.questions == 1)
                // Nothing connects again by itself, not even for a request.
                await #expect(throws: VFSError.connectionLost) { try await harness.look() }
                #expect(harness.states == states)
                #expect(harness.sessions.count == 1)

                let connecting = harness.connect()
                try await waitUntil { harness.passwordQuestions == 2 }
                harness.answerPasswords(with: newPassword)
                try await connecting.value
                try await harness.look()
                #expect(harness.links == 2)
                #expect(harness.questions == 2)
            }
        }
    }

    // MARK: F18

    /// Four sessions beside the pool hold the four passive ports, each with an `EPSV` whose port nobody dials. How vsftpd
    /// then refuses is described at `Fault_FTP_PassivePorts`.
    @Test func aJobWaitsForAPassivePort() async throws {
        let content = SeededContent(seed: 71).bytes(at: 0, count: 100_000)
        try await withPoolFolder(on: .ftpMain) { folder in
            try await withHarness(.ftp(.ftpMain), FTPTestLink.Setup(limits: FTPTimeLimits())) { harness in
                harness.answerPasswords(with: try #require(TestEndpoints.password))
                try await harness.local.writeFile(.named("f"), content)
                try await harness.connect().value
                let ports = Recorder<FTPSession>()
                try await withCleanup {
                    try await takeEveryPort(ports)
                    let run = try await harness.copy(["f"], to: folder) { _ in
                        for session in ports.values { await session.disconnect() }
                    }
                    // The pool gives the refused session out once more, which is lost. A server that has not yet seen the
                    // end of the four can refuse again.
                    #expect(run.failures.prefix(2) == [.serverBusy(), .connectionLost])
                    #expect(run.states.last == .completed, "\(run)")
                } cleanup: {
                    for session in ports.values { await session.disconnect() }
                }
                try await expectUndisturbed(harness)
            }
            try await outsideThePool(.ftpMain) { files async throws in
                #expect(try await files.entries(folder).map(\.name.display) == ["f"])
                #expect(try await files.readAll(folder.appending("f")) == content)
            }
        }
    }

    /// vsftpd tries a few ports at random, so it can refuse while one is free.
    private func takeEveryPort(_ ports: Recorder<FTPSession>) async throws {
        let password = try #require(TestEndpoints.password)
        try await waitUntil {
            let session = try await FTPSession.connect(
                to: .ftp(.ftpMain), needCredential: { _ in Secret(bytes: password.utf8) })
            if try await session.command(CommandLine("EPSV")).code == 229 {
                ports.append(session)
            } else {
                await session.disconnect()
            }
            return ports.values.count == 4
        }
    }

    // MARK: Helpers

    /// The connection has stood all the time, and only the first login asked.
    private func expectUndisturbed(_ harness: FTPPoolHarness) async throws {
        try await harness.look()
        #expect(harness.states == [.connecting, .connected])
        #expect(harness.links == 1)
        #expect(harness.questions == 1)
    }

    private func withHarness(
        _ spec: ConnectionSpec, _ setup: FTPTestLink.Setup, _ body: (FTPPoolHarness) async throws -> Void
    ) async throws {
        let harness = try FTPPoolHarness(spec: spec, setup: setup)
        try await withCleanup {
            try await body(harness)
        } cleanup: {
            await harness.close()
        }
    }
}
