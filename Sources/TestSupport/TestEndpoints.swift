import Foundation
import Testing

/// A server of `docs/testing.md` section 6.
public struct TestServer: Sendable {
    public let name: String
    public let key: String
}

extension TestServer {
    public static let sshMain = TestServer(name: "sshMain", key: "CFM_TEST_SSH_MAIN")
    public static let sshBastion = TestServer(name: "sshBastion", key: "CFM_TEST_SSH_BASTION")
    public static let sshBastionNoForward = TestServer(name: "sshBastionNoForward", key: "CFM_TEST_SSH_BASTION_NOFWD")
    public static let sshTOTP = TestServer(name: "sshTOTP", key: "CFM_TEST_SSH_TOTP")
    /// The proxy `ssh-swap`: `sshd-main`, until a test of the fault tier switches it.
    public static let sshSwap = TestServer(name: "sshSwap", key: "CFM_TEST_SSH_SWAP")
    public static let sshNoSFTP = TestServer(name: "sshNoSFTP", key: "CFM_TEST_SSH_NOSFTP")
    public static let sshDropbear = TestServer(name: "sshDropbear", key: "CFM_TEST_SSH_DROPBEAR")
    /// SFTP only, in a chroot.
    public static let sshChroot = TestServer(name: "sshChroot", key: "CFM_TEST_SSH_CHROOT")
    public static let sshSFTPGo = TestServer(name: "sshSFTPGo", key: "CFM_TEST_SSH_SFTPGO")
    public static let ftpMain = TestServer(name: "ftpMain", key: "CFM_TEST_FTP_MAIN")
    public static let ftpTLS13 = TestServer(name: "ftpTLS13", key: "CFM_TEST_FTP_TLS13")
    public static let ftpNoReuse = TestServer(name: "ftpNoReuse", key: "CFM_TEST_FTP_NOREUSE")
    public static let ftpsImplicit = TestServer(name: "ftpsImplicit", key: "CFM_TEST_FTPS_IMPLICIT")
    public static let ftpLegacy = TestServer(name: "ftpLegacy", key: "CFM_TEST_FTP_LEGACY")
    public static let ftpSelfSigned = TestServer(name: "ftpSelfSigned", key: "CFM_TEST_FTP_SELFSIGNED")
    public static let ftpWrongHost = TestServer(name: "ftpWrongHost", key: "CFM_TEST_FTP_WRONGHOST")
    public static let ftpExpired = TestServer(name: "ftpExpired", key: "CFM_TEST_FTP_EXPIRED")
    public static let ftpBadPASV = TestServer(name: "ftpBadPASV", key: "CFM_TEST_FTP_BADPASV")
    public static let ftpSFTPGo = TestServer(name: "ftpSFTPGo", key: "CFM_TEST_FTP_SFTPGO")
    public static let ftpProFTPD = TestServer(name: "ftpProFTPD", key: "CFM_TEST_FTP_PROFTPD")
    public static let s3Main = TestServer(name: "s3Main", key: "CFM_TEST_S3_MAIN")
    public static let s3Second = TestServer(name: "s3Second", key: "CFM_TEST_S3_SECOND")
    public static let davApache = TestServer(name: "davApache", key: "CFM_TEST_DAV_APACHE")
    public static let davApacheDigest = TestServer(name: "davApacheDigest", key: "CFM_TEST_DAV_APACHE_DIGEST")
    public static let davApacheTLS = TestServer(name: "davApacheTLS", key: "CFM_TEST_DAV_APACHE_TLS")
    public static let davNginx = TestServer(name: "davNginx", key: "CFM_TEST_DAV_NGINX")
    public static let davHacdias = TestServer(name: "davHacdias", key: "CFM_TEST_DAV_HACDIAS")
    public static let davSFTPGo = TestServer(name: "davSFTPGo", key: "CFM_TEST_DAV_SFTPGO")
    public static let davNextcloud = TestServer(name: "davNextcloud", key: "CFM_TEST_DAV_NEXTCLOUD")
    public static let tlsSelfSigned = TestServer(name: "tlsSelfSigned", key: "CFM_TEST_TLS_SELFSIGNED")
    public static let tlsWrongHost = TestServer(name: "tlsWrongHost", key: "CFM_TEST_TLS_WRONGHOST")
    public static let tlsExpired = TestServer(name: "tlsExpired", key: "CFM_TEST_TLS_EXPIRED")
    public static let tls12Only = TestServer(name: "tls12Only", key: "CFM_TEST_TLS_12ONLY")
    public static let tls13Only = TestServer(name: "tls13Only", key: "CFM_TEST_TLS_13ONLY")
    public static let smbMain = TestServer(name: "smbMain", key: "CFM_TEST_SMB_MAIN")
}

/// Where the test servers are: each key from the environment, else from `.env.generated`.
public struct TestEndpoints: Sendable {
    let environment: [String: String]
    let envFile: URL

    public init(environment: [String: String], envFile: URL) {
        self.environment = environment
        self.envFile = envFile
    }

    public static let current = TestEndpoints(
        environment: ProcessInfo.processInfo.environment,
        envFile: URL(filePath: #filePath)  // <root>/Sources/TestSupport/TestEndpoints.swift
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Servers/.env.generated"))

    public static var sshMain: String? { current.value(for: TestServer.sshMain.key) }
    public static var sshBastion: String? { current.value(for: TestServer.sshBastion.key) }
    public static var sshSwap: String? { current.value(for: TestServer.sshSwap.key) }
    public static var ftpMain: String? { current.value(for: TestServer.ftpMain.key) }
    /// The account of the test servers, and the directory with its keys.
    public static var user: String? { current.value(for: "CFM_TEST_USER") }
    public static var password: String? { current.value(for: "CFM_TEST_PASSWORD") }
    public static var keyDirectory: String? { current.value(for: "CFM_TEST_KEY_DIR") }
    /// Whether the servers are those of `scripts/test-servers up --native`, which keep their files on a volume of the Mac.
    public static var isNative: Bool { current.value(for: "CFM_TEST_RUNTIME") == "native" }
    public static var s3AccessKey: String? { current.value(for: "CFM_TEST_S3_ACCESS_KEY") }
    public static var s3SecretKey: String? { current.value(for: "CFM_TEST_S3_SECRET_KEY") }

    /// An empty value counts as none, so the environment can also switch off a server that the file lists.
    public func value(for key: String) -> String? {
        if let value = environment[key] { return value.isEmpty ? nil : value }
        guard let text = try? String(contentsOf: envFile, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if pair.count == 2, pair[0] == key { return pair[1].isEmpty ? nil : String(pair[1]) }
        }
        return nil
    }
}

extension Trait where Self == ConditionTrait {
    /// Skips the suite or test when `server` has no endpoint; fails it when `CFM_TEST_REQUIRE_SERVERS` is `1`.
    public static func requires(_ server: TestServer) -> Self {
        requires(server, endpoints: .current)
    }

    /// Skips the suite with the native servers, whose sshd takes keys only (`testing.md` section 6).
    public static var requiresPasswordLogin: Self {
        .disabled("the native sshd takes no passwords") { TestEndpoints.isNative }
    }

    static func requires(_ server: TestServer, endpoints: TestEndpoints) -> Self {
        .enabled("server \(server.name) not running") {
            if endpoints.value(for: server.key) != nil { return true }
            if endpoints.environment["CFM_TEST_REQUIRE_SERVERS"] == "1" {
                throw MissingServer(server: server)
            }
            return false
        }
    }
}

private struct MissingServer: Error, CustomStringConvertible {
    let server: TestServer

    var description: String {
        "server \(server.name) not running: \(server.key) has no value, and CFM_TEST_REQUIRE_SERVERS is 1"
    }
}
