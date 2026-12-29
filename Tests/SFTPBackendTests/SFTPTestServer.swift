import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend
@testable import SSHTransport

/// Logs in to a server of `TestEndpoints` with a key, opens the sftp subsystem and gives the channel to `body`. Ends the
/// connection and removes the folder also when `body` throws.
///
/// No `ssh` of it tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and
/// not from `HOME`, so the config of the test's home names a key that does not exist.
func withSFTPChannel(to server: TestServer, _ body: (any SSHChannel) async throws -> Void) async throws {
    let endpoint = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
    let host = String(try #require(endpoint.first))
    let port = try #require(endpoint.last.flatMap { UInt16($0) })

    // Short, because the limit for the path of a socket is 104 bytes.
    let root = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
    let files = FileManager.default
    defer { try? files.removeItem(atPath: root) }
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
    // A copy, because `ssh` refuses a key that others can read.
    let key = "\(root)/id_ed25519"
    try files.copyItem(atPath: "\(try #require(TestEndpoints.keyDirectory))/id_ed25519", toPath: key)
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)

    var spec = ConnectionSpec(name: "n", protocol: .sftp, host: host)
    spec.port = port
    spec.user = TestEndpoints.user
    var options = SFTPOptions()
    options.ssh.authentication = .key
    options.ssh.privateKeyPath = key
    spec.options = .sftp(options)

    let settings = SSHTransportSettings(
        runtimeDirectory: "\(root)/run", knownHosts: KnownHostsStore(path: "\(root)/known_hosts"),
        homeDirectory: "\(root)/home", userName: "test", authSocket: nil, askpassPath: askpassTool.path)
    let transport = SSHProcessTransport(settings: settings, connection: UUID(), peerCheck: .none)
    do {
        try await transport.connect(spec, prompts: HostKeyApproval())
        try await body(try await transport.openSubsystem("sftp"))
    } catch {
        await transport.disconnect()
        throw error
    }
    await transport.disconnect()
    #expect(try files.contentsOfDirectory(atPath: "\(root)/run") == [])
    #expect(try await remainingProcesses(under: root) == [])
}

/// Accepts the key of the host and refuses every other question.
private struct HostKeyApproval: SSHPromptHandler {
    func answer(_ question: PromptClass, text: String) async -> Secret? { nil }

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

/// The processes with `root` in their arguments, which every `ssh` of the test has; what is left after at most 1 s.
private func remainingProcesses(under root: String) async throws -> [String] {
    let end = ContinuousClock.now + .seconds(1)
    while true {
        let left = try await onDedicatedThread {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: "/bin/ps")
            process.arguments = ["-axww", "-o", "pid=,args="]
            process.standardOutput = output
            try process.run()
            let list = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return String(decoding: list, as: UTF8.self).split(separator: "\n").filter { $0.contains(root) }
                .map(String.init)
        }
        if left.isEmpty || ContinuousClock.now >= end { return left }
        try await Task.sleep(for: .milliseconds(20))
    }
}

extension SFTPSession {
    var loginFolder: VFSPath {
        get throws { try VFSPath(components: home.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) }) }
    }

    /// A file that is not there is no error.
    func remove(_ path: VFSPath) async throws {
        let bytes = path.sftpBytes
        let reply = try await pipeline.request { .remove(id: $0, path: bytes) }
        if case .status(_, .noSuchFile, _) = reply { return }
        try await pipeline.checkStatus(reply, path: path, operation: "REMOVE")
    }
}
