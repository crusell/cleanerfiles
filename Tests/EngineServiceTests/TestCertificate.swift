import CryptoKit
import Foundation
import NIOSSL
import TestSupport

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
        let arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost",
            "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1", "-keyout", keyFile, "-out", certificateFile,
        ]
        try await onDedicatedThread { try TestCertificates.openssl(arguments, in: directory) }
        let certificate = try NIOSSLCertificate.fromPEMFile(certificateFile)[0]
        return TestCertificate(
            certificate: certificate, key: try NIOSSLPrivateKey(file: keyFile, format: .pem),
            sha256: Data(SHA256.hash(data: try certificate.toDERBytes())))
    }
}
