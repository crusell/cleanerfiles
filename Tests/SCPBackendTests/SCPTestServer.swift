import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend
@testable import SSHTransport

/// A user of the legacy SCP test servers (`Tests/Servers/images/sshd` and `images/dropbear`).
enum SCPTestUser: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// The main test user, with `sh` or `ash` and the seed tree. Logs in with the generated key.
    case main
    case bash, fish, tcsh
    /// bash, with a `.bashrc` that prints on both streams.
    case noisy

    /// The others have the main user's name with a suffix, and its password.
    var name: String? {
        guard let user = TestEndpoints.user else { return nil }
        return self == .main ? user : "\(user)-\(rawValue)"
    }

    var testDescription: String { rawValue }
}

/// A login over legacy SCP. Whoever opens it calls close().
///
/// No `ssh` of it tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and
/// not from `HOME`, so the config of the test's home names a key that does not exist.
final class SCPTestConnection: Sendable {
    let transport: SSHProcessTransport
    /// Holds everything that the connection writes.
    private let root: String

    private init(transport: SSHProcessTransport, root: String) {
        self.transport = transport
        self.root = root
    }

    static func open(to server: TestServer, as user: SCPTestUser = .main) async throws -> SCPTestConnection {
        let endpoint = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
        return try await open(
            host: String(try #require(endpoint.first)), port: try #require(endpoint.last.flatMap { UInt16($0) }),
            as: user)
    }

    /// Any address, for the connect errors of C46. Leaves nothing behind when it throws.
    static func open(host: String, port: UInt16, as user: SCPTestUser = .main) async throws -> SCPTestConnection {
        // Short, because the limit for the path of a socket is 104 bytes.
        let root = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        let files = FileManager.default
        do {
            for folder in ["", "/home", "/home/.ssh", "/run"] {
                try files.createDirectory(
                    atPath: root + folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try """
            Host *
              IdentityAgent none
              IdentitiesOnly yes
              IdentityFile \(root)/none

            """.write(toFile: "\(root)/home/.ssh/config", atomically: true, encoding: .utf8)

            var spec = ConnectionSpec(name: "n", protocol: .scp, host: host)
            spec.port = port
            spec.user = user.name
            var options = SSHOptions()
            if user == .main {
                // A copy, because `ssh` refuses a key that others can read.
                let key = "\(root)/id_ed25519"
                try files.copyItem(atPath: "\(try #require(TestEndpoints.keyDirectory))/id_ed25519", toPath: key)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)
                options.authentication = .key
                options.privateKeyPath = key
            } else {
                options.authentication = .password
            }
            spec.options = .scp(options)

            let settings = SSHTransportSettings(
                runtimeDirectory: "\(root)/run", knownHosts: KnownHostsStore(path: "\(root)/known_hosts"),
                homeDirectory: "\(root)/home", userName: "test", authSocket: nil, askpassPath: askpassTool.path)
            let transport = SSHProcessTransport(settings: settings, connection: UUID(), peerCheck: .none)
            do {
                try await transport.connect(spec, prompts: PasswordAnswer(password: TestEndpoints.password))
            } catch {
                await transport.disconnect()
                throw error
            }
            return SCPTestConnection(transport: transport, root: root)
        } catch {
            try? files.removeItem(atPath: root)
            throw error
        }
    }

    /// A session of its own on this connection, with its own probe.
    func openFileSystem(id: FileSystemID, limits: SCPTimeLimits = SCPTimeLimits()) async throws -> SCPFileSystem {
        try await SCPFileSystem.open(id: id, on: transport, limits: limits)
    }

    /// Ends ssh, checks that no socket is left, and removes the temporary folder.
    func close() async throws {
        await transport.disconnect()
        let files = FileManager.default
        defer { try? files.removeItem(atPath: root) }
        #expect(try files.contentsOfDirectory(atPath: "\(root)/run") == [])
    }
}

/// Opens a connection and one file system, runs body and closes both, also when body throws.
func withSCPFileSystem(
    on server: TestServer, as user: SCPTestUser = .main, id: FileSystemID = .connection(UUID()),
    limits: SCPTimeLimits = SCPTimeLimits(), _ body: (SCPFileSystem) async throws -> Void
) async throws {
    let connection = try await SCPTestConnection.open(to: server, as: user)
    try await withCleanup {
        try await body(try await connection.openFileSystem(id: id, limits: limits))
    } cleanup: {
        try await connection.close()
    }
}

/// Accepts the key of the host and answers a question for a password with the test password.
private struct PasswordAnswer: SSHPromptHandler {
    let password: String?

    func answer(_ question: PromptClass, text: String) async -> Secret? {
        guard question == .password, let password else { return nil }
        return Secret(bytes: password.utf8)
    }

    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision { .trust }

    func hostKeyNotSaved(host: String, port: UInt16) async {}

    func notice(_ text: String) async {}
}

/// Next to the test bundle in the build folder.
private let askpassTool: URL = {
    #if os(macOS)
        let products = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()
    #else
        let products = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
    #endif
    return products.appending(path: "cfm-askpass")
}()

private final class BundleMarker {}

extension SCPFileSystem {
    /// The home folder that the probe found.
    var home: VFSPath { probe.home }
}
