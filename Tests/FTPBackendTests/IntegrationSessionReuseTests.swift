import Diagnostics
import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// TLS on data connections against vsftpd (protocols.md section 6.2 and ADR 0007). The certificates of the servers come
/// from the test authority, which is made anew with the servers.
@Suite(
    .serialized, .tags(.ftp), .requires(.ftpMain), .requires(.ftpTLS13), .requires(.ftpNoReuse),
    .requires(.ftpsImplicit), .timeLimit(.minutes(3)),
    .serverEvidence("vsftpd-tls12", "vsftpd-tls13", "vsftpd-noreuse", "vsftpd-implicit"))
struct Integration_FTP_SessionReuse {
    /// One server and how the client speaks to it.
    struct Way: Sendable, CustomTestStringConvertible {
        let server: TestServer
        var secure: ConnectionProtocol = .ftpsExplicit
        /// false is the hook of testing.md F12: data connections offer no TLS session.
        var reusesSession = true
        /// nil leaves the version to the server.
        var newestVersion: TLSVersion?

        var testDescription: String {
            server.name + (newestVersion == .tlsv12 ? ", TLS 1.2" : "")
        }
    }

    /// All but `ftpNoReuse` require that a data connection resumes the session of its control connection.
    static let ways = [
        Way(server: .ftpMain),
        Way(server: .ftpTLS13),
        Way(server: .ftpNoReuse, reusesSession: false),
        Way(server: .ftpsImplicit, secure: .ftpsImplicit),
        Way(server: .ftpsImplicit, secure: .ftpsImplicit, newestVersion: .tlsv12),
    ]

    private static let size = 64 << 20
    private static let pieceSize = 256 * 1024

    @Test(arguments: ways)
    func listUploadAndDownload(_ way: Way) async throws {
        let path = "scratch/reuse-\(UUID().uuidString)"
        do {
            try await transfer(path, way)
        } catch {
            _ = try? await delete(path, way)
            throw error
        }
        #expect(try await delete(path, way) == 250)
    }

    private func transfer(_ path: String, _ way: Way) async throws {
        let session = try await connect(way)
        let tls = try #require(await session.tls)
        let content = SeededContent(seed: 64)

        let listing = try await readAll(try await session.download("LIST"))
        #expect(String(decoding: listing, as: UTF8.self).contains("scratch"))

        let sink = try await session.upload("STOR", Array(path.utf8))
        for offset in stride(from: 0, to: Self.size, by: Self.pieceSize) {
            try await sink.write(content.bytes(at: UInt64(offset), count: Self.pieceSize))
        }
        try await sink.finish()

        let size = try await session.command("SIZE", Array(path.utf8))
        #expect(size.code == 213)
        #expect(size.text.hasSuffix("\(Self.size)"))

        let source = try await session.download("RETR", Array(path.utf8))
        var count = 0
        while let piece = try await source.read(upTo: Self.pieceSize) {
            let isSame = piece == content.bytes(at: UInt64(count), count: piece.count)
            try #require(isSame, "the download differs after \(count) bytes")
            count += piece.count
        }
        #expect(count == Self.size)

        // A refused session would have been repeated over a new control connection, with a new `TLSSession`.
        #expect(await session.tls === tls)
        #expect(tls.resumedConnections == (way.reusesSession ? 3 : 0))
        await session.disconnect()
    }

    /// vsftpd-tls12 refuses a data connection with a full handshake: the transfer is repeated once, over a new control
    /// connection, and the second refusal is the result. vsftpd 3.0.5 then closes the control connection.
    @Test func aRefusedSessionLeadsToOneNewControlConnection() async throws {
        let session = try await connect(Way(server: .ftpMain, reusesSession: false))
        let first = try #require(await session.tls)
        // Found again in the log of the server, so that only what follows it is counted.
        let marker = "marker-\(UUID().uuidString)"
        _ = try await session.command("SIZE", Array(marker.utf8))

        let error = await #expect(throws: VFSError.self) {
            _ = try await readAll(try await session.download("LIST"))
        }
        guard case .other(domain: "ftp", code: 522, message: _) = error else {
            Issue.record("not the refusal of the server: \(String(describing: error))")
            return
        }
        #expect(await session.tls !== first)
        await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
        await session.disconnect()

        let log = try await ComposeStack().logs("vsftpd-tls12")
        let after = try #require(log.components(separatedBy: marker).dropFirst().last)
        #expect(after.components(separatedBy: "OK LOGIN").count - 1 == 1)
    }

    private func connect(_ way: Way) async throws -> FTPSession {
        let endpoint = try #require(TestEndpoints.current.value(for: way.server.key)).split(separator: ":")
        var spec = ConnectionSpec(protocol: way.secure, host: String(endpoint[0]))
        spec.port = UInt16(endpoint[1])
        spec.user = TestEndpoints.user
        let password = try #require(TestEndpoints.password)
        let authority = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR")) + "/ca.pem"
        return try await FTPSession.connect(
            to: spec,
            makeTLSConfiguration: {
                var configuration = TLSConfiguration.makeClientConfiguration()
                configuration.trustRoots = .file(authority)
                configuration.maximumTLSVersion = way.newestVersion
                return configuration
            },
            needCredential: { _ in Secret(bytes: password.utf8) }, reusesTLSSession: way.reusesSession)
    }

    /// Over a session of its own, so that it works after a failure as well. Returns the code of the reply.
    private func delete(_ path: String, _ way: Way) async throws -> Int {
        let session = try await connect(way)
        let reply = try await session.command("DELE", Array(path.utf8))
        await session.disconnect()
        return reply.code
    }
}
