import CryptoKit
import Foundation
import NIOSSL

/// A self-signed certificate for localhost and 127.0.0.1 with its key. Made at run time, because no private key is
/// checked in (testing.md section 21).
struct TestCertificate: Sendable {
    let certificate: NIOSSLCertificate
    let key: NIOSSLPrivateKey
    /// Of the certificate in DER form.
    let sha256: Data

    private static let first = Task { try await make() }
    private static let second = Task { try await make() }

    /// The one of every server, made once for each run.
    static func usual() async throws -> TestCertificate { try await first.value }

    /// Another one, for a server whose certificate has changed.
    static func changed() async throws -> TestCertificate { try await second.value }

    private static func make() async throws -> TestCertificate {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let certificateFile = directory.appending(path: "certificate.pem").path
        let keyFile = directory.appending(path: "key.pem").path
        try await openssl([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
            "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1", "-keyout", keyFile, "-out", certificateFile,
        ])
        let certificate = try NIOSSLCertificate.fromPEMFile(certificateFile)[0]
        return TestCertificate(
            certificate: certificate, key: try NIOSSLPrivateKey(file: keyFile, format: .pem),
            sha256: Data(SHA256.hash(data: try certificate.toDERBytes())))
    }

    private struct Failed: Error {
        let status: Int32
    }

    private static func openssl(_ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let status = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw Failed(status: status) }
    }
}
