import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// The certificate of a data connection that does not resume the TLS session (security.md section 7.2). The client
/// trusts every certificate here.
@Suite(.tags(.ftp), .timeLimit(.minutes(2)))
struct Unit_FTP_DataCertificate {
    private static let rejected = VFSError.certificateRejected(reason: "the data connection has another certificate")
    private static let replies = [
        ("150 Go on", "226 Done"), ("150 Go on", "425 No session"), ("150 Go on", "426 Aborted"),
        ("150 Go on", "522 Session reuse required"), (nil, "425 No session"), (nil, "522 Session reuse required"),
    ]

    @Test(arguments: SecureWay.all)
    func anotherCertificateFailsTheTransferWhateverTheServerSays(way: SecureWay) async throws {
        let content = transferPattern(1 << 20)
        let server = try FTPSTransferServer(version: way.version) { _, transfer in
            let (first, last) = Self.replies[transfer]
            return .init(first: first, usesOtherCertificate: true, content: content, last: last)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for (first, last) in Self.replies {
                    await #expect(throws: Self.rejected, "\(first ?? "") \(last)") {
                        try await way.transfer(session, content)
                    }
                }
                try await expectInStep(session)
                #expect(await session.tls?.resumedConnections == 0)
                try await waitUntil { server.closedDataConnections == Self.replies.count }
            }
            #expect(server.commands.count == 1)
            #expect(server.commands[0].count { $0 == way.command } == Self.replies.count)
            #expect(server.uploads.allSatisfy { $0.bytes.isEmpty && !$0.endedInOrder })
        }
    }

    /// 421 also ends the control connection.
    @Test(arguments: SecureWay.all, ["150 Go on", nil])
    func a421DoesNotHideTheCertificate(way: SecureWay, first: String?) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: first, usesOtherCertificate: true, last: "421 Bye", endsControl: true)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: Self.rejected) { try await way.transfer(session, [1]) }
            }
            #expect(server.commands.count == 1)
        }
    }

    /// The client reads the reply before the end of the handshake, although the certificate has come.
    @Test(arguments: SecureWay.tls12, ["425 No session", "426 Aborted", "421 Bye"])
    func aReplyDuringTheHandshakeDoesNotHideTheCertificate(way: SecureWay, last: String) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, transfer in
            .init(
                first: transfer == 0 ? "150 Go on" : nil, usesOtherCertificate: true,
                answersBeforeHandshakeEnds: .milliseconds(50),
                last: last, endsControl: last.hasPrefix("421"))
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                for _ in 0..<(last.hasPrefix("421") ? 1 : 2) {
                    await #expect(throws: Self.rejected) { try await way.transfer(session, [1]) }
                }
            }
            #expect(server.commands.count == 1)
            #expect(server.uploads.allSatisfy { $0.bytes.isEmpty })
        }
    }

    /// The reply says that the file is complete, although no byte of it was sent.
    @Test(arguments: SecureWay.tls12.filter(\.isUpload), ["150 Go on", nil])
    func aSuccessDuringTheHandshakeDoesNotHideTheCertificate(way: SecureWay, first: String?) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: first, usesOtherCertificate: true, answersBeforeHandshakeEnds: .milliseconds(50))
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                await #expect(throws: Self.rejected) { try await way.transfer(session, [1]) }
            }
            #expect(server.commands.count == 1)
        }
    }

    /// The client's loop stands still until both have come, so it finds them in one turn, in either order.
    @Test(arguments: SecureWay.all, ["425 No session", "550 No"])
    func aReplyThatComesTogetherWithTheCertificateDoesNotHideIt(way: SecureWay, last: String) async throws {
        let sendsCertificate = Flag()
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(usesOtherCertificate: true, answersWithCertificate: sendsCertificate, last: last)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let transfer = Task { try await way.transfer(session, [1]) }
                try await waitUntil { server.stoppedHandshakes == 1 }
                // The client has read `150` by then.
                try await Task.sleep(for: .milliseconds(20))
                let loop = try #require(await session.openingData.values.first?.loop)
                // Other tests use this thread too, so it stops only until the server has sent both.
                loop.execute {
                    sendsCertificate.set()
                    let end = ContinuousClock.now + .seconds(1)
                    while server.sentCertificates == 0, .now < end { usleep(100) }
                }
                await #expect(throws: Self.rejected) { try await transfer.value }
            }
            #expect(server.commands.count == 1)
        }
    }

    /// Only an alert before the reply, or a reply that says so, tells of a refused session.
    @Test(arguments: SecureWay.tls12, ["150 Go on", nil])
    func anAlertAfterARefusalDoesNotRepeatTheTransfer(way: SecureWay, first: String?) async throws {
        let endsHandshake = Flag()
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(
                first: first, usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1),
                endsHandshake: endsHandshake, endsHandshakeWithAlert: true, last: "550 No")
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let transfer = Task { try await way.transfer(session, [1]) }
                while await !session.hasRefusalAfterHandshake() { try await Task.sleep(for: .milliseconds(1)) }
                endsHandshake.set()
                await #expect(throws: VFSError.other(domain: "ftp", code: 550, message: "No")) {
                    try await transfer.value
                }
                try await expectInStep(session)
            }
            #expect(server.commands.count == 1)
        }
    }

    /// The caller can try again, whatever ends the handshake.
    @Test(arguments: SecureWay.tls12.filter(\.isUpload), ["226 Done", "421 Bye"])
    func aHandshakeThatFailsAfterTheReplyIsALostConnection(way: SecureWay, last: String) async throws {
        let endsHandshake = Flag()
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(
                usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1), endsHandshake: endsHandshake,
                endsHandshakeWithAlert: true, last: last, endsControl: last.hasPrefix("421"))
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode) { session in
                let transfer = Task { try await way.transfer(session, [1]) }
                while await !session.hasRefusalAfterHandshake() { try await Task.sleep(for: .milliseconds(1)) }
                endsHandshake.set()
                await #expect(throws: VFSError.connectionLost) { try await transfer.value }
            }
            #expect(server.commands.count == 1)
        }
    }

    /// The wait for the end of the handshake has the limit of a connection.
    @Test(arguments: SecureWay.tls12, ["150 Go on", nil])
    func aHandshakeThatDoesNotEndDoesNotHoldTheRefusal(way: SecureWay, first: String?) async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.reply = .seconds(1_000_000)
        limits.abort = .seconds(1_000_000)
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: first, usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1), last: "550 No")
        }
        try await server.run { [limits] server in
            try await withSecureSession(server, mode: way.mode, limits: limits, clock: clock) { session in
                let time = Task {
                    try await waitUntil { server.stoppedHandshakes == 1 }
                    // After `150` the limit runs already, so the refusal must have come. The clock stands still until then.
                    while first != nil, await !session.hasRefusalAfterHandshake() {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    while true {
                        try await Task.sleep(for: .milliseconds(1))
                        clock.advance(by: .seconds(1))
                    }
                }
                defer { time.cancel() }
                await #expect(throws: VFSError.other(domain: "ftp", code: 550, message: "No")) {
                    try await way.transfer(session, [1])
                }
                try await expectInStep(session)
            }
        }
    }

    /// The time for the reply was enough for the certificate too.
    @Test(arguments: SecureWay.tls12)
    func aMissingReplyIsNotFollowedByAWaitForTheHandshake(way: SecureWay) async throws {
        let clock = ManualClock()
        var limits = FTPTimeLimits()
        limits.connect = .seconds(1_000_000)
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: nil, usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1), last: nil)
        }
        try await server.run { [limits] server in
            try await withSecureSession(server, mode: way.mode, limits: limits, clock: clock) { session in
                let time = Task {
                    try await waitUntil { server.stoppedHandshakes == 1 }
                    while true {
                        try await Task.sleep(for: .milliseconds(1))
                        clock.advance(by: .seconds(1))
                    }
                }
                defer { time.cancel() }
                await #expect(throws: VFSError.timedOut) { try await way.transfer(session, [1]) }
            }
        }
    }

    /// The refusal gives the turn back, and `disconnect` still knows the connection. The clock stands still.
    @Test(arguments: SecureWay.tls12, ["150 Go on", nil])
    func disconnectEndsAHandshakeAfterARefusal(way: SecureWay, first: String?) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: first, usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1), last: "550 No")
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, clock: ManualClock()) { session in
                let transfer = Task { try await way.transfer(session, [1]) }
                try await waitUntil { server.stoppedHandshakes == 1 }
                // Its turn comes after that of the transfer.
                try await expectInStep(session)
                await session.disconnect()
                await #expect(throws: VFSError.other(domain: "ftp", code: 550, message: "No")) {
                    try await transfer.value
                }
                try await waitUntil { server.closedDataConnections == 1 }
            }
        }
    }

    /// Nothing waits for the end of the handshake then. The clock stands still.
    @Test(arguments: SecureWay.tls12, ["150 Go on", nil])
    func disconnectEndsAHandshakeThatDoesNotEnd(way: SecureWay, first: String?) async throws {
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(first: first, usesOtherCertificate: true, answersBeforeHandshakeEnds: .hours(1), last: nil)
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, clock: ManualClock()) { session in
                let transfer = Task { try await way.transfer(session, [1]) }
                try await waitUntil { server.stoppedHandshakes == 1 }
                await session.disconnect()
                await #expect(throws: VFSError.connectionLost) { try await transfer.value }
                try await waitUntil { server.closedDataConnections == 1 }
            }
        }
    }

    /// A caller can then still tell what was refused, as for a resume.
    @Test(arguments: SecureWay.tls12)
    func aRefusalDuringTheHandshakeFailsTheOpening(way: SecureWay) async throws {
        let endsHandshake = Flag()
        let server = try FTPSTransferServer(version: way.version) { _, _ in
            .init(answersBeforeHandshakeEnds: .hours(1), endsHandshake: endsHandshake, last: "554 No")
        }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, reusesTLSSession: false) { session in
                let end = Task {
                    while await !session.hasRefusalAfterHandshake() { try await Task.sleep(for: .milliseconds(1)) }
                    endsHandshake.set()
                }
                defer { end.cancel() }
                await #expect(throws: VFSError.other(domain: "ftp", code: 554, message: "No")) {
                    if way.isUpload {
                        _ = try await session.upload("STOR", Array("a".utf8))
                    } else {
                        _ = try await session.download("RETR", Array("a".utf8))
                    }
                }
                try await expectInStep(session)
            }
            #expect(server.uploads.allSatisfy { $0.bytes.isEmpty })
        }
    }

    @Test(arguments: SecureWay.all)
    func aFullHandshakeWithTheSameCertificateSucceeds(way: SecureWay) async throws {
        let content = transferPattern(1 << 20)
        let server = try FTPSTransferServer(version: way.version) { _, _ in .init(content: content) }
        try await server.run { server in
            try await withSecureSession(server, mode: way.mode, reusesTLSSession: false) { session in
                let received = try await way.transfer(session, content)
                #expect(received == (way.isUpload ? [] : content))
                try await expectInStep(session)
                #expect(await session.tls?.resumedConnections == 0)
            }
            #expect(server.commands.count == 1)
            #expect(server.uploads == (way.isUpload ? [.init(bytes: content, endedInOrder: true)] : []))
        }
    }
}

extension FTPSession {
    /// The refusal has come and waits for the end of the handshake.
    fileprivate func hasRefusalAfterHandshake() async -> Bool {
        guard let data = openingData.values.first else { return false }
        return (try? await data.loop.submit { data.handler.value.errorAfterHandshake != nil }.get()) ?? false
    }
}
