import Diagnostics
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// Every backend needs TLS 1.2 (security.md section 4.1), also when the configuration of the caller allows less.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_TLSMinimum {
    @Test(arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit])
    func aServerWithOnlyTLS11IsRejected(protocol: ConnectionProtocol) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: `protocol` == .ftpsImplicit, version: .tlsv11) { tls in
            await #expect(throws: VFSError.certificateRejected(reason: "TLS version")) {
                _ = try await connect(`protocol`, to: tls)
            }
        }
        #expect(!server.lines.contains { $0.text != "AUTH TLS" })
    }

    @Test(arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit])
    func aServerWithTLS12IsAccepted(protocol: ConnectionProtocol) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: `protocol` == .ftpsImplicit, version: .tlsv12) { tls in
            let session = try await connect(`protocol`, to: tls)
            await session.disconnect()
        }
        #expect(server.lines.contains { $0.text == "USER demo" })
    }

    private func connect(_ protocol: ConnectionProtocol, to server: TLSServer) async throws -> FTPSession {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([server.certificate])
        configuration.minimumTLSVersion = .tlsv1
        let allowsTLS10 = configuration
        var spec = spec(`protocol`, port: UInt16(server.port))
        spec.host = "localhost"
        return try await FTPSession.connect(
            to: spec, makeTLSConfiguration: { allowsTLS10 },
            needCredential: { _ in Secret(bytes: "secret".utf8) })
    }
}
