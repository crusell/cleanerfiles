import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// Answers what `ssh` asks and records it. Every host key is trusted, unless `decide` says something else.
final class ScriptedPrompts: SSHPromptHandler {
    private let recorded = Recorder<PromptClass>()
    private let recordedTexts = Recorder<String>()
    private let recordedRequests = Recorder<HostKeyRequest>()
    private let recordedNotSaved = Recorder<String>()
    private let reply: @Sendable (PromptClass) async -> String?
    private let decide: @Sendable (HostKeyRequest) async -> HostKeyDecision

    /// `reply` returns nil to refuse.
    init(
        reply: @escaping @Sendable (PromptClass) async -> String? = { _ in nil },
        decide: @escaping @Sendable (HostKeyRequest) async -> HostKeyDecision = { _ in .trust }
    ) {
        self.reply = reply
        self.decide = decide
    }

    /// Without those about host keys.
    var questions: [PromptClass] { recorded.values }
    /// What the user sees of each of `questions`.
    var texts: [String] { recordedTexts.values }
    var hostKeyRequests: [HostKeyRequest] { recordedRequests.values }
    /// `host:port` of every trusted key that was not saved.
    var notSaved: [String] { recordedNotSaved.values }

    func answer(_ question: PromptClass, text: String) async -> Secret? {
        recorded.append(question)
        recordedTexts.append(text)
        return await reply(question).map { Secret(bytes: $0.utf8) }
    }

    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
        recordedRequests.append(request)
        return await decide(request)
    }

    func hostKeyNotSaved(host: String, port: UInt16) async { recordedNotSaved.append("\(host):\(port)") }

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
    let knownHosts: KnownHostsStore
    let settings: SSHTransportSettings
    let transport: SSHProcessTransport

    var home: String { "\(root)/home" }
    var runtimeDirectory: String { "\(root)/run" }

    init(
        connection: ConnectionID = UUID(), loginTimeLimit: Duration = .seconds(50), knownHostsFolder: String? = nil,
        authSocket: String? = nil, keepAliveInterval: Duration = .seconds(30)
    ) throws {
        try self.init(
            root: Self.newRoot(), connection: connection, loginTimeLimit: loginTimeLimit,
            knownHostsFolder: knownHostsFolder, authSocket: authSocket, keepAliveInterval: keepAliveInterval)
    }

    static func newRoot() -> String { "/tmp/cfm-\(UUID().uuidString.prefix(8))" }

    /// Creates `root`. `knownHostsFolder` is the name of a folder in it for the known_hosts file; it is not created here.
    /// Without one the file is in `root`. With `authSocket`, `ssh` may use the agent behind it.
    init(
        root: String, connection: ConnectionID = UUID(), loginTimeLimit: Duration = .seconds(50),
        knownHostsFolder: String? = nil, authSocket: String? = nil, keepAliveInterval: Duration = .seconds(30)
    ) throws {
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
        knownHosts = KnownHostsStore(path: "\(root)/\(knownHostsFolder.map { "\($0)/" } ?? "")known_hosts")
        settings = SSHTransportSettings(
            runtimeDirectory: "\(root)/run", knownHosts: knownHosts, homeDirectory: "\(root)/home",
            userName: "test", authSocket: authSocket, askpassPath: askpassTool.path)
        transport = SSHProcessTransport(
            settings: settings, connection: connection, peerCheck: .none, loginTimeLimit: loginTimeLimit,
            keepAliveInterval: keepAliveInterval)
    }

    /// Names of the askpass sockets, the control socket, the generated file and the scratch file.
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

    func key(_ name: String) throws -> String { try copyOfKey(name, in: root) }
}

/// A copy of a key of the test servers that `ssh` accepts whatever the mode of the original.
func copyOfKey(_ name: String, in folder: String) throws -> String {
    let directory = try #require(TestEndpoints.keyDirectory)
    let copy = "\(folder)/\(name)"
    try FileManager.default.copyItem(atPath: "\(directory)/\(name)", toPath: copy)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy)
    return copy
}

/// Ends the connection and removes the folder also when `body` throws.
func withSSHTestConnection(
    loginTimeLimit: Duration = .seconds(50), knownHostsFolder: String? = nil, authSocket: String? = nil,
    keepAliveInterval: Duration = .seconds(30), _ body: (SSHTestConnection) async throws -> Void
) async throws {
    let test = try SSHTestConnection(
        loginTimeLimit: loginTimeLimit, knownHostsFolder: knownHostsFolder, authSocket: authSocket,
        keepAliveInterval: keepAliveInterval)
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
            return try .innerServer(through: TestEndpoints.sshBastion)
        }
    }

    /// `ssh` processes in the group of a master that has logged in.
    var processesInGroup: Int { self == .direct ? 1 : 2 }
}

extension ConnectionSpec {
    /// The test user on a server of `TestEndpoints`.
    static func testServer(
        _ endpoint: String?, _ proto: ConnectionProtocol = .sftp, user: String? = TestEndpoints.user,
        authentication: SSHAuthentication = .password, keyPath: String? = nil
    ) throws -> ConnectionSpec {
        let parts = try #require(endpoint).split(separator: ":")
        return .ssh(
            proto, host: String(parts[0]), port: UInt16(parts[1]), user: user, authentication: authentication,
            keyPath: keyPath)
    }

    /// `sshd-inner`, a name that only the bastions can reach. With passwords for both.
    static func innerServer(through bastion: String?) throws -> ConnectionSpec {
        let user = try #require(TestEndpoints.user)
        return .ssh(
            host: "sshd-inner", port: 22, user: user, jumpHost: "\(user)@\(try #require(bastion))",
            authentication: .password)
    }
}

// MARK: Host keys

/// The name under which `ssh` writes the server into known_hosts.
func knownHostsName(_ endpoint: String?) throws -> String {
    let parts = try #require(endpoint).split(separator: ":")
    return parts[1] == "22" ? String(parts[0]) : "[\(parts[0])]:\(parts[1])"
}

/// What `ssh-keygen -l` says about each key of a public key or known-hosts file: fingerprint, name or comment, and type.
func keyFingerprints(of path: String) async throws -> [(fingerprint: String, name: String, type: String)] {
    let list = try await tool(["-l", "-f", path], ["LC_ALL": "C"], program: URL(filePath: "/usr/bin/ssh-keygen"))
    try #require(list.status == 0)
    return try String(decoding: list.output, as: UTF8.self).split(separator: "\n").map { line in
        let fields = line.split(separator: " ")
        try #require(fields.count >= 4)
        return (String(fields[1]), String(fields[2]), String(fields[fields.count - 1]))
    }
}

/// A name that no other test and no server has.
func randomUser() -> String { "cfm-\(UUID().uuidString.prefix(8).lowercased())" }

/// Shows that `refused` never tried to log in as `user`, a name that only this test has (testing.md section 8.2). `sshd`
/// logs `Invalid user <name>` for an attempt. Two other new names try before and after it, so that the part of the log
/// that is read is known to cover all of `refused`.
func expectNoAuthenticationAttempt(
    by user: String, at endpoint: String?, log service: String, _ refused: () async throws -> Void
) async throws {
    let (before, after) = (randomUser(), randomUser())
    try await failToLogIn(as: before, at: endpoint)
    try await refused()
    try await failToLogIn(as: after, at: endpoint)

    let stack = try ComposeStack()
    let log = try await withDeadline(.seconds(10)) {
        while true {
            let log = try await stack.logs(service, lines: 5000)
            if log.contains("Invalid user \(after) ") { return log }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    #expect(log.contains("Invalid user \(before) "))
    #expect(!log.contains(user))
}

/// Trusts the key and then fails with a wrong password.
private func failToLogIn(as user: String, at endpoint: String?) async throws {
    try await withSSHTestConnection { test in
        await expectRefusedLogin(on: test, try .testServer(endpoint, user: user), prompts: answering("wrong"))
    }
}

/// Returns the reason.
@discardableResult
func expectRefusedLogin(
    on test: SSHTestConnection, _ spec: ConnectionSpec, prompts: ScriptedPrompts
) async -> String? {
    let error = await #expect(throws: VFSError.self) { try await test.transport.connect(spec, prompts: prompts) }
    guard case .authenticationFailed(let reason) = error else {
        Issue.record("\(String(describing: error))")
        return nil
    }
    return reason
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

/// Shows that the connection runs commands.
func expectEcho(on test: SSHTestConnection) async throws {
    let channel = try await test.transport.openExec("echo in")
    #expect(try await channel.readToEnd() == Data("in\n".utf8))
    #expect(await channel.close() == 0)
}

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
