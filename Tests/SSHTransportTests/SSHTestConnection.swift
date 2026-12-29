import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// Answers what `ssh` asks and records it. A question about a host key is answered with the fingerprint in it, unless
/// `approvesHostKeys` is false; then it goes to `reply` like the others.
final class ScriptedPrompts: SSHPromptHandler {
    private let recorded = Recorder<PromptClass>()
    private let approvesHostKeys: Bool
    private let reply: @Sendable (PromptClass) async -> String?

    /// `reply` returns nil to refuse.
    init(approvesHostKeys: Bool = true, reply: @escaping @Sendable (PromptClass) async -> String? = { _ in nil }) {
        self.approvesHostKeys = approvesHostKeys
        self.reply = reply
    }

    var questions: [PromptClass] { recorded.values }
    /// Without those about host keys.
    var secretQuestions: [PromptClass] {
        questions.filter { question in
            if case .hostKey = question { false } else { true }
        }
    }

    func answer(_ question: PromptClass, text: String) async -> Secret? {
        recorded.append(question)
        if approvesHostKeys, case .hostKey(let key) = question { return Secret(bytes: key.fingerprint.utf8) }
        return await reply(question).map { Secret(bytes: $0.utf8) }
    }

    func notice(_ text: String) async {}
}

/// The answer to every question is `password`.
func answering(_ password: String) -> ScriptedPrompts { ScriptedPrompts { _ in password } }

/// A transport with a home, a runtime directory and a known_hosts file of its own. No `ssh` of it, a jump host's
/// included, tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and not
/// from `HOME`, so the config of the test's home names a key that does not exist.
struct SSHTestConnection: Sendable {
    /// Short, because the limit for the path of a socket is 104 bytes.
    let root: String
    let settings: SSHTransportSettings
    let transport: SSHProcessTransport

    var home: String { "\(root)/home" }
    var runtimeDirectory: String { "\(root)/run" }

    init(connection: ConnectionID = UUID(), loginTimeLimit: Duration = .seconds(50)) throws {
        try self.init(root: Self.newRoot(), connection: connection, loginTimeLimit: loginTimeLimit)
    }

    static func newRoot() -> String { "/tmp/cfm-\(UUID().uuidString.prefix(8))" }

    /// Creates `root`.
    init(root: String, connection: ConnectionID = UUID(), loginTimeLimit: Duration = .seconds(50)) throws {
        self.root = root
        for folder in ["", "/home", "/home/.ssh", "/run"] {
            try FileManager.default.createDirectory(
                atPath: root + folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try """
        Host *
          IdentityAgent none
          IdentitiesOnly yes
          IdentityFile \(root)/none

        """.write(toFile: "\(root)/home/.ssh/config", atomically: true, encoding: .utf8)
        settings = SSHTransportSettings(
            runtimeDirectory: "\(root)/run", knownHostsFile: "\(root)/known_hosts", homeDirectory: "\(root)/home",
            userName: "test", authSocket: nil, askpassPath: askpassTool.path)
        transport = SSHProcessTransport(
            settings: settings, connection: connection, peerCheck: .none, loginTimeLimit: loginTimeLimit)
    }

    /// Names of the askpass sockets, the control socket and the generated file.
    var runtimeFiles: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: runtimeDirectory)) ?? []
    }
    var askpassSockets: [String] { runtimeFiles.filter { $0.hasPrefix("a") } }

    /// Waits for the start of the master and returns the id of the process and of its group.
    func startedMaster() async throws -> pid_t {
        try await withDeadline(.seconds(30)) { [transport] in
            while true {
                if let pid = await transport.masterPID { return pid }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// The `ssh` processes of this test: every one has the unique `root` in its arguments, a jump host's included.
    func processes() async throws -> [RunningProcess] { try await runningProcesses(under: root) }

    /// A copy of a key of the test servers that `ssh` accepts whatever the mode of the original.
    func key(_ name: String) throws -> String {
        let directory = try #require(TestEndpoints.keyDirectory)
        let copy = "\(root)/\(name)"
        try FileManager.default.copyItem(atPath: "\(directory)/\(name)", toPath: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy)
        return copy
    }
}

/// Ends the connection and removes the folder also when `body` throws.
func withSSHTestConnection(
    loginTimeLimit: Duration = .seconds(50), _ body: (SSHTestConnection) async throws -> Void
) async throws {
    let test = try SSHTestConnection(loginTimeLimit: loginTimeLimit)
    defer { try? FileManager.default.removeItem(atPath: test.root) }
    do {
        try await body(test)
    } catch {
        await test.transport.disconnect()
        throw error
    }
    await test.transport.disconnect()
    #expect(test.runtimeFiles == [])
    #expect(try await remainingProcesses(under: test.root) == [])
}

struct RunningProcess: Equatable {
    let pid: pid_t
    let group: pid_t
    let arguments: String
}

/// Those with `root` in their arguments.
func runningProcesses(under root: String) async throws -> [RunningProcess] {
    let list = try await tool(
        ["-axww", "-o", "pid=,pgid=,args="], ["LC_ALL": "C"], program: URL(filePath: "/bin/ps"))
    try #require(list.status == 0)
    return String(decoding: list.output, as: UTF8.self).split(separator: "\n").compactMap { line in
        let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard fields.count == 3, fields[2].contains(root), let pid = pid_t(fields[0]), let group = pid_t(fields[1])
        else { return nil }
        return RunningProcess(pid: pid, group: group, arguments: String(fields[2]))
    }
}

/// What is left after at most 1 s.
func remainingProcesses(under root: String) async throws -> [RunningProcess] {
    let end = ContinuousClock.now + .seconds(1)
    while true {
        let left = try await runningProcesses(under: root)
        if left.isEmpty || ContinuousClock.now >= end { return left }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// How a test reaches its server. Behind a jump host the master starts a second `ssh`, in its own process group.
enum Route: String, Sendable, Codable, CaseIterable {
    case direct, jumpHost

    /// Passwords for every hop.
    func spec() throws -> ConnectionSpec {
        switch self {
        case .direct: return try .testServer(TestEndpoints.sshMain)
        case .jumpHost:
            let user = try #require(TestEndpoints.user)
            // Only the bastion can reach this name.
            return .ssh(
                host: "sshd-inner", port: 22, user: user, jumpHost: "\(user)@\(try #require(TestEndpoints.sshBastion))",
                authentication: .password)
        }
    }

    /// `ssh` processes in the group of a master that has logged in.
    var processesInGroup: Int { self == .direct ? 1 : 2 }
}

extension ConnectionSpec {
    /// The test user on a server of `TestEndpoints`.
    static func testServer(
        _ endpoint: String?, _ proto: ConnectionProtocol = .sftp, authentication: SSHAuthentication = .password,
        keyPath: String? = nil
    ) throws -> ConnectionSpec {
        let parts = try #require(endpoint).split(separator: ":")
        return .ssh(
            proto, host: String(parts[0]), port: UInt16(parts[1]),
            user: TestEndpoints.user, authentication: authentication, keyPath: keyPath)
    }
}

/// Whether no process is left in the group.
func isGroupGone(_ group: pid_t, within limit: Duration = .seconds(1)) async -> Bool {
    await hasEnded(-group, by: .now + limit)
}

/// Whether `kill` finds nothing any more; a negative id means a process group. Asks at least once. A process that was
/// killed together with its parent stays until launchd or init has reaped it, so this waits up to `end`.
func hasEnded(_ id: pid_t, by end: ContinuousClock.Instant) async -> Bool {
    while true {
        if hasEnded(id) { return true }
        guard ContinuousClock.now < end else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

func hasEnded(_ id: pid_t) -> Bool { kill(id, 0) == -1 && errno == ESRCH }

/// The `ssh` that serves the channel.
func processID(of channel: any SSHChannel) throws -> pid_t { try #require(channel as? SSHProcessChannel).pid }

extension SSHChannel {
    /// Everything up to the end of the output.
    func readToEnd() async throws -> Data {
        var output = Data()
        while let more = try await read(upTo: 64 << 10) { output += more }
        return output
    }

    /// Starts an SFTP session: SSH_FXP_INIT with version 3. The answer is SSH_FXP_VERSION with version 3 and extensions,
    /// which are not read.
    func startSFTP() async throws {
        try await write(Data([0, 0, 0, 5, 1, 0, 0, 0, 3]))
        #expect(try await read(exactly: 9)[4...] == Data([2, 0, 0, 0, 3]))
    }

    /// Exactly `count` bytes.
    func read(exactly count: Int) async throws -> Data {
        var output = Data()
        while output.count < count { output += try #require(try await read(upTo: count - output.count)) }
        return output
    }
}
