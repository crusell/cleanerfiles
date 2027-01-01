import CryptoKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

/// The evaluation of the system, with certificates that are made for the run. The test CA is an anchor of the one
/// evaluation only: nothing goes into a keychain or into the trust settings.
@Suite(.tags(.unit, .security), .timeLimit(.minutes(2)))
struct Unit_Engine_SystemTrust {
    private static let host = TestCertificates.host

    private func failures(
        _ chain: [Data], host: String = host, anchors: [Data] = []
    ) async throws -> Set<CertificateFailure> {
        try await SystemTrust(extraAnchors: anchors).evaluate(chain, host: host).failures
    }

    @Test func aChainToAnAnchorIsTrusted() async throws {
        let made = try await TestCertificates.made()
        #expect(try await failures([made.valid, made.authority], anchors: [made.authority]) == [])
        #expect(try await failures([made.valid], anchors: [made.authority]) == [], "The server leaves the CA out")
    }

    @Test func anUnknownAuthority() async throws {
        let made = try await TestCertificates.made()
        #expect(try await failures([made.valid, made.authority]) == [.untrustedIssuer])
        #expect(try await failures([made.valid]) == [.untrustedIssuer], "No chain can be built")
    }

    @Test func aSelfSignedCertificate() async throws {
        let made = try await TestCertificates.made()
        #expect(try await failures([made.selfSigned]) == [.untrustedIssuer])
    }

    /// The system names the ten years or the short key first.
    @Test func aSelfSignedCertificateOfAnOldDevice() async throws {
        let made = try await TestCertificates.made()
        #expect(try await failures([made.withoutSAN]) == [.untrustedIssuer])
        #expect(try await failures([made.tenYears]) == [.untrustedIssuer])
        #expect(try await failures([made.shortKey]) == [.untrustedIssuer])
    }

    @Test func aStrictnessFindingUnderATrustedIssuerIsNoneOfTheExcusable() async throws {
        let made = try await TestCertificates.made()
        #expect(try await failures([made.tooLong, made.authority], anchors: [made.authority]) == [.other])
    }

    @Test func anotherHost() async throws {
        let made = try await TestCertificates.made()
        let chain = [made.valid, made.authority]
        #expect(
            try await failures(chain, host: "other.test", anchors: [made.authority]) == [.hostNameMismatch])
    }

    @Test func outsideTheValidity() async throws {
        let made = try await TestCertificates.made()
        for leaf in [made.expired, made.notYetValid] {
            #expect(try await failures([leaf, made.authority], anchors: [made.authority]) == [.notValidNow])
        }
    }

    @Test func twoFailuresAreBothFound() async throws {
        let made = try await TestCertificates.made()
        #expect(
            try await failures([made.expired, made.authority], host: "other.test", anchors: [made.authority])
                == [.hostNameMismatch, .notValidNow])
    }

    /// An excused failure must not hide one that has no exception.
    @Test func whatStandsBehindAnExcusableFailureIsFound() async throws {
        let made = try await TestCertificates.made()
        #expect(
            try await failures([made.tooLong, made.authority], host: "other.test", anchors: [made.authority])
                .contains(.other))
    }

    @Test func anAddressAsHost() async throws {
        let made = try await TestCertificates.made()
        let chain = [made.address, made.authority]
        #expect(try await failures(chain, host: "127.0.0.1", anchors: [made.authority]) == [])
        #expect(try await failures(chain, host: "::1", anchors: [made.authority]) == [])
        #expect(try await failures(chain, host: "127.0.0.2", anchors: [made.authority]) == [.hostNameMismatch])
    }

    @Test func theSummaries() async throws {
        let made = try await TestCertificates.made()
        let chain = try await SystemTrust().evaluate([made.valid, made.authority], host: Self.host).chain
        #expect(chain.map(\.subject) == [Self.host, "Test CA"])
        #expect(chain.map(\.issuer) == ["Test CA", "Test CA"])
        #expect(chain.map(\.sha256) == [made.valid, made.authority].map { Data(SHA256.hash(data: $0)) })
        let leaf = try #require(chain.first)
        #expect(leaf.notAfter.timeIntervalSince(leaf.notBefore) == 100 * 86_400)
    }

    @Test func theSummariesAreBounded() async throws {
        let made = try await TestCertificates.made()
        let many = [made.valid] + Array(repeating: made.authority, count: 20)
        #expect(try await SystemTrust().evaluate(many, host: Self.host).chain.count == 10)
        let long = try #require(try await SystemTrust().evaluate([made.longName], host: Self.host).chain.first)
        #expect(long.subject == String(repeating: "x", count: 200))
        #expect(long.issuer == long.subject)
    }

    @Test(arguments: [[], [Data()], [Data("no certificate".utf8)]])
    func noCertificateIsAnError(chain: [Data]) async {
        await #expect(throws: VFSError.self) { try await SystemTrust().evaluate(chain, host: Self.host) }
    }
}

/// Certificates in DER form, made once for the run with `/usr/bin/openssl`. The keys go with the folder.
struct TestCertificates: Sendable {
    static let host = "host.test"

    let authority: Data
    /// These are signed by `authority`, each for 100 days.
    let valid, expired, notYetValid, address: Data
    /// For more days than the system allows.
    let tooLong: Data
    let selfSigned, otherSelfSigned, withoutSAN, tenYears, shortKey, longName: Data

    private static let making = Task { try await onDedicatedThread { try make() } }

    static func made() async throws -> TestCertificates { try await making.value }

    private static func make() throws -> TestCertificates {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-certificates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        func der(_ name: String) throws -> Data {
            try openssl(["x509", "-in", "\(name).pem", "-outform", "DER", "-out", "\(name).der"], in: folder)
            return try Data(contentsOf: folder.appending(path: "\(name).der"))
        }
        func selfSigned(
            _ name: String, subject: String = host, bits: Int = 2_048, days: Int = 90, san: Bool = false
        ) throws -> Data {
            try openssl(
                [
                    "req", "-x509", "-newkey", "rsa:\(bits)", "-nodes", "-keyout", "\(name).key", "-out",
                    "\(name).pem", "-days", "\(days)", "-subj", subject.hasPrefix("/") ? subject : "/CN=\(subject)",
                ] + (san ? ["-addext", "subjectAltName=DNS:\(host)"] : []), in: folder)
            return try der(name)
        }
        func issued(_ name: String, from start: Int, days: Int = 100, san: String = "DNS:\(host)") throws -> Data {
            let configuration = """
                [ca]
                default_ca = authority
                [authority]
                new_certs_dir = .
                database = \(name).txt
                serial = \(name).serial
                default_md = sha256
                policy = any
                x509_extensions = leaf
                [any]
                commonName = supplied
                [leaf]
                basicConstraints = CA:FALSE
                extendedKeyUsage = serverAuth
                subjectAltName = \(san)
                """
            try Data(configuration.utf8).write(to: folder.appending(path: "\(name).cnf"))
            try Data().write(to: folder.appending(path: "\(name).txt"))
            try Data("\(String(UInt32.random(in: 0x1000_0000...0x7FFF_FFFF), radix: 16))\n".utf8)
                .write(to: folder.appending(path: "\(name).serial"))
            try openssl(
                [
                    "req", "-newkey", "rsa:2048", "-nodes", "-keyout", "\(name).key", "-out", "\(name).csr",
                    "-subj", "/CN=\(host)",
                ], in: folder)
            let first = Date(timeIntervalSinceNow: Double(start) * 86_400)
            try openssl(
                [
                    "ca", "-batch", "-notext", "-config", "\(name).cnf", "-cert", "authority.pem", "-keyfile",
                    "authority.key", "-in", "\(name).csr", "-out", "\(name).pem", "-startdate", stamp(first),
                    "-enddate", stamp(first + Double(days) * 86_400),
                ], in: folder)
            return try der(name)
        }

        return TestCertificates(
            authority: try selfSigned("authority", subject: "Test CA", days: 3_650),
            valid: try issued("valid", from: -1),
            expired: try issued("expired", from: -200),
            notYetValid: try issued("notYetValid", from: 50),
            address: try issued("address", from: -1, san: "IP:127.0.0.1,IP:::1"),
            tooLong: try issued("tooLong", from: -1, days: 3_650),
            selfSigned: try selfSigned("selfSigned", san: true),
            otherSelfSigned: try selfSigned("otherSelfSigned", san: true),
            withoutSAN: try selfSigned("withoutSAN"),
            tenYears: try selfSigned("tenYears", days: 3_650),
            shortKey: try selfSigned("shortKey", bits: 1_024),
            // `openssl` limits a common name to 64 characters, but not this field.
            longName: try selfSigned("longName", subject: "/DC=" + String(repeating: "x", count: 300)))
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        return formatter.string(from: date)
    }

    private struct Failed: Error { let arguments: [String] }

    private static func openssl(_ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/openssl")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try startAndWatch(process).wait()
        guard process.terminationStatus == 0 else { throw Failed(arguments: arguments) }
    }
}
