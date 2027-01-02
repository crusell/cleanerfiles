import Diagnostics
import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// Whole transfers of an FTPS session (protocols.md sections 6.2 and 6.3).
@Suite(.tags(.ftp), .timeLimit(.minutes(2)))
struct Unit_FTP_SecureTransfer {
    // MARK: - Success

    @Test(arguments: SecureWay.downloads, ["RETR", "LIST"])
    func aDownloadArrivesWhole(way: SecureWay, command: String) async throws {
        let content = transferPattern(3 << 20)
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(content: content) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for count in 1...2 {
                    let source = try await session.download(command, command == "LIST" ? nil : Array("a".utf8))
                    #expect(try await readAll(source) == content)
                    #expect(await session.tls?.resumedConnections == count)
                }
                try await expectInStep(session)
                try await waitUntil { server.closedDataConnections == 2 }
            }
            #expect(server.commands.count == 1)
        }
    }

    @Test(arguments: SecureWay.uploads, [0, 3 << 20])
    func anUploadArrivesWholeAndEndsInOrder(way: SecureWay, size: Int) async throws {
        let content = transferPattern(size)
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init() }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for count in 1...2 {
                    try await way.transfer(session, content)
                    #expect(await session.tls?.resumedConnections == count)
                }
                try await expectInStep(session)
                try await waitUntil { server.closedDataConnections == 2 }
            }
            let whole = FTPSTransferServer.Upload(bytes: content, endedInOrder: true)
            #expect(server.uploads == [whole, whole])
            #expect(server.commands.count == 1)
        }
    }

    // MARK: - Failure

    /// Anyone on the way can close TCP, so the 226 proves nothing.
    @Test(arguments: SecureWay.downloads, [0, 3 << 20])
    func aDownloadWithoutCloseNotifyFailsAlthough226Came(way: SecureWay, size: Int) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(content: transferPattern(size), sendsCloseNotify: false)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.connectionLost) { try await way.transfer(session, []) }
                try await expectInStep(session)
            }
        }
    }

    /// With TLS the end of the data proves that all of it has come, so no command is spent on the size.
    @Test(arguments: SecureWay.downloads, [["SIZE"], ["MLST type*;size*;", "SIZE"]])
    func aDownloadIsNotCheckedBySize(way: SecureWay, features: [String]) async throws {
        let server = try FTPSTransferServer(version: way.version, features: features) { _, _ in
            .init(content: transferPattern(1_000))
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                #expect(session.features.supports("SIZE"))
                let files = FTPFileSystem(id: .connection(UUID()), session: session)
                #expect(try await readAll(files.openRead(path("a"), offset: 0)) == transferPattern(1_000))
                try await expectInStep(session)
            }
            #expect(!server.commands.joined().contains { $0.hasPrefix("SIZE") || $0.hasPrefix("MLST") })
        }
    }

    /// More than the kernel takes, so the client is still writing when the server closes.
    @Test(arguments: SecureWay.uploads)
    func anUploadThatTheServerCutsNeverSucceeds(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(takesOnly: 1000) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: VFSError.connectionLost) {
                    try await way.transfer(session, transferPattern(32 << 20))
                }
                try await expectInStep(session)
            }
        }
    }

    /// The server leaves the data connection open.
    @Test(arguments: SecureWay.uploads)
    func aRefusalInTheMiddleEndsTheUpload(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(takesOnly: 5, refusesWithoutClosing: true, last: "552 Quota")
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let sink = try await session.upload("STOR", Array("a".utf8))
                try await sink.write(Data("hello".utf8))
                try await waitUntil { await !session.isWaitingForReply }
                await #expect(throws: VFSError.quotaExceeded) { try await sink.write(Data("hello".utf8)) }
                try await expectInStep(session)
            }
        }
    }

    @Test(arguments: SecureWay.uploads)
    func aSuccessBeforeTheEndOfTheUploadIsAFailure(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(takesOnly: 5) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let sink = try await session.upload("STOR", Array("a".utf8))
                try await sink.write(Data("hello".utf8))
                try await waitUntil { await !session.isWaitingForReply }
                await #expect(throws: VFSError.connectionLost) { try await sink.finish() }
                try await expectInStep(session)
            }
        }
    }

    /// Each transfer is refused twice, the second time on a new control connection, which the next transfer uses first.
    /// `Unit_FTP_SessionOwnership` has the rest of it.
    @Test(arguments: SecureWay.all)
    func aRefusalOfTheServerIsReported(way: SecureWay) async throws {
        let server = try FTPSTransferServer(version: way.version) { control, transfer in
            switch transfer == 0 ? max(control - 1, 0) : control {
            case 0: .init(takesOnly: 0, last: "522 Session reuse required")
            case 1: .init(takesOnly: 0, last: "425 No session")
            default: .init(handshake: .alert, last: "522 Session reuse required")
            }
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for (code, text) in [
                    (522, "Session reuse required"), (425, "No session"), (522, "Session reuse required"),
                ] {
                    await #expect(throws: VFSError.other(domain: "ftp", code: code, message: text)) {
                        try await way.transfer(session, [])
                    }
                }
                try await expectInStep(session)
            }
            #expect(server.commands.count == 4)
        }
    }

    // MARK: - A handshake that the server never answers

    @Test(arguments: SecureWay.all.filter { $0.version == .tlsv13 })
    func cancellingASilentHandshakeKeepsTheSession(way: SecureWay) async throws {
        let clock = ManualClock()
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(handshake: .silent) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, clock: clock) { session in
                let transfer = Task { try await way.transfer(session, []) }
                // The keep-alive, which starts after the first reply, and the limit.
                await clock.waitForSleepers(2)
                try await waitUntil { server.openedDataConnections == 1 }
                let waiting = Task { try await session.command(CommandLine("NOOP")) }
                try await waitUntil { await session.waitingCommands == 1 }
                let time = try await ContinuousClock().measure {
                    transfer.cancel()
                    await #expect(throws: VFSError.cancelled) { try await transfer.value }
                    try await waitUntil { server.closedDataConnections == 1 }
                    #expect(try await waiting.value.code == 200)
                }
                #expect(time < .seconds(1))
                try await expectInStep(session)
                #expect(await !session.isWaitingForReply)
            }
            #expect(server.commands.count == 1)
            #expect(server.commands[0].suffix(3) == [way.command, "NOOP", "PWD"])
        }
    }

    /// The limit is the one of a connection, not the longer one of a data stall.
    @Test(arguments: SecureWay.all.filter { $0.version == .tlsv13 })
    func aSilentHandshakeTimesOut(way: SecureWay) async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.keepAlive = .seconds(25)
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(handshake: .silent) }
        try await server.run { [limits] server in
            try await withSecureSession(server, mode: way.mode, limits: limits, clock: clock) { session in
                let transfer = Task { try await way.transfer(session, []) }
                // The keep-alive, which starts after the first reply, and the limit.
                await clock.waitForSleepers(2)
                clock.advance(by: .seconds(19))
                #expect(clock.sleeperCount == 2)
                clock.advance(by: .seconds(1))
                await #expect(throws: VFSError.timedOut) { try await transfer.value }
                try await expectInStep(session)
            }
        }
    }
}

// MARK: - Helpers

/// A kind of transfer over FTPS.
struct SecureWay: Sendable, CustomTestStringConvertible {
    let version: TLSVersion
    let mode: FTPDataMode
    let isUpload: Bool

    static let all = [TLSVersion.tlsv12, .tlsv13].flatMap { version in
        [FTPDataMode.passive, .active].flatMap { mode in
            [false, true].map { SecureWay(version: version, mode: mode, isUpload: $0) }
        }
    }
    static let downloads = all.filter { !$0.isUpload }
    static let uploads = all.filter(\.isUpload)
    /// For `Answer.answersBeforeHandshakeEnds`.
    static let tls12 = all.filter { $0.version == .tlsv12 }

    var command: String { isUpload ? "STOR a" : "RETR a" }
    var testDescription: String { "\(command), \(mode), \(version)" }

    /// The whole transfer: uploads `content`, or downloads to the end and returns what came.
    @discardableResult
    func transfer(_ session: FTPSession, _ content: [UInt8]) async throws -> [UInt8] {
        guard isUpload else { return try await readAll(session.download("RETR", Array("a".utf8))) }
        let sink = try await session.upload("STOR", Array("a".utf8))
        for start in stride(from: 0, to: content.count, by: 1 << 20) {
            try await sink.write(Data(content[start..<min(start + 1 << 20, content.count)]))
        }
        try await sink.finish()
        return []
    }
}

/// Accepts every certificate and records for which connection it was asked.
func acceptingVerifier(_ uses: Recorder<CertificateUse> = Recorder()) -> CertificateVerifier {
    { _, use in uses.append(use) }
}

/// Logs in to `server` over implicit FTPS, with `verifyCertificate` without any trusted root. Runs `body` and disconnects.
func withSecureSession(
    _ server: FTPSTransferServer, mode: FTPDataMode = .passive, reusesTLSSession: Bool = true,
    verifyCertificate: CertificateVerifier? = nil, limits: FTPTimeLimits = FTPTimeLimits(),
    clock: any Clock<Duration> = SuspendingClock(),
    _ body: (FTPSession) async throws -> Void
) async throws {
    let spec = spec(.ftpsImplicit, port: UInt16(server.port))
    var configuration = server.clientConfiguration
    // The verifier alone decides.
    if verifyCertificate != nil { configuration.trustRoots = .certificates([]) }
    let usedConfiguration = configuration
    let session = try await FTPSession.connect(
        to: spec, mode: mode, makeTLSConfiguration: { usedConfiguration }, verifyCertificate: verifyCertificate,
        needCredential: { _ in Secret(bytes: "secret".utf8) }, limits: limits, clock: clock,
        reusesTLSSession: reusesTLSSession)
    do {
        try await body(session)
    } catch {
        Issue.record(error)
    }
    await session.disconnect()
}
