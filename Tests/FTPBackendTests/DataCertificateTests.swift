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
