import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import TestSupport

/// A TLS server on loopback that sends one byte to each client. A TLS 1.3 server sends its session tickets with its
/// first data, so a client that has the byte has the tickets too.
struct TLSServer {
    let certificate: NIOSSLCertificate
    let version: TLSVersion
    let port: Int

    /// Of every server without a certificate of its own, because a new key takes longer than most tests. It also names the
    /// address: a client that connects to `localhost` tries `::1` first, where somebody else can have the same port.
    private static let shared = Result { try newCertificate() }

    /// Runs `body` with a server that speaks only `version` and has a certificate for `certificateNames`, or else the
    /// shared one. `accept` gives each connection its handlers.
    static func with(
        _ version: TLSVersion, certificateNames: String? = nil,
        accept: @escaping @Sendable (any Channel, NIOSSLContext) throws -> Void = { channel, context in
            try channel.pipeline.syncOperations.addHandlers(NIOSSLServerHandler(context: context), Greeter())
        },
        _ body: (TLSServer) async throws -> Void
    ) async throws {
        let (certificate, key) = try certificateNames.map(newCertificate) ?? shared.get()
        let context = try serverContext(certificate, key, version)
        let channel = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try accept(channel, context) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let server = TLSServer(certificate: certificate, version: version, port: channel.localAddress?.port ?? 0)
        try await withCleanup {
            try await body(server)
        } cleanup: {
            try await channel.close()
        }
    }

    /// A server that speaks only `version`.
    static func serverContext(
        _ certificate: NIOSSLCertificate, _ key: NIOSSLPrivateKey, _ version: TLSVersion
    ) throws -> NIOSSLContext {
        // Nothing here touches session caching or tickets: the server keeps the defaults.
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(key))
        configuration.minimumTLSVersion = version
        configuration.maximumTLSVersion = version
        return try NIOSSLContext(configuration: configuration)
    }

    /// A client that trusts only this server's certificate and speaks only its version.
    func clientConfiguration() -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([certificate])
        configuration.minimumTLSVersion = version
        configuration.maximumTLSVersion = version
        return configuration
    }

    /// Made at run time, because no private key is checked in (testing.md section 21).
    static func newCertificate(
        names: String = "DNS:localhost,IP:127.0.0.1"
    ) throws -> (NIOSSLCertificate, NIOSSLPrivateKey) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let certificate = directory.appending(path: "certificate.pem").path
        let key = directory.appending(path: "key.pem").path
        _ = try openssl([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
            "-addext", "subjectAltName=\(names)", "-keyout", key, "-out", certificate,
        ])
        return (
            try NIOSSLCertificate.fromPEMFile(certificate)[0], try NIOSSLPrivateKey(file: key, format: .pem)
        )
    }
}

struct OpenSSLFailed: Error {
    let output: String
}

/// Runs `openssl` and returns what it printed. `Q` ends `s_client`, which cannot wait for input from `/dev/null`.
func openssl(_ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/openssl")
    process.arguments = arguments
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = output
    // Before the start: writing to a process that has already ended would end the test run with SIGPIPE.
    try input.fileHandleForWriting.write(contentsOf: Data("Q\n".utf8))
    try input.fileHandleForWriting.close()
    try process.run()
    let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw OpenSSLFailed(output: text) }
    return text
}

private final class Greeter: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: "x")), promise: nil)
    }
}
