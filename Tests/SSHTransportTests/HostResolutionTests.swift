import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The system `ssh` runs with `-G` only, so it connects nowhere. It reads a generated `-F` file, which includes the
/// config that the test writes in a temporary home directory, and never anything of the real one.
@Suite(.tags(.unit, .ssh), .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")))
struct Unit_SSH_HostResolution {
    private static let password = "alice@target.example's password: "
    private static let target = """
        Host target
          HostName target.example
          User alice

        """

    @Test(.timeLimit(.minutes(1))) func everyJumpHostOfAChainIsResolved() async throws {
        let config =
            Self.target + """
                  ProxyJump carol@middle:2200
                Host middle
                  HostName middle.example
                  ProxyJump outer
                Host outer
                  HostName outer.example
                  User olga
                """
        try await withHome(config) { home in
            let resolution = try await home.resolve()
            #expect(resolution.target.user == "alice")
            #expect(resolution.target.name == "target.example")
            #expect(resolution.target.jumpHosts == ["carol@middle:2200"])
            #expect(Set(resolution.jumpHosts.keys) == ["carol@middle:2200", "outer"])
            #expect(resolution.jumpHosts["carol@middle:2200"]?.user == "carol")
            #expect(resolution.jumpHosts["carol@middle:2200"]?.name == "middle.example")
            #expect(resolution.jumpHosts["outer"]?.user == "olga")
            #expect(resolution.jumpHosts["outer"]?.name == "outer.example")
            #expect(classPassword(resolution) == .password)
        }
    }

    @Test(.timeLimit(.minutes(1))) func jumpHostsThatNameEachOtherAreResolvedOnce() async throws {
        let config =
            Self.target + """
                  ProxyJump one,two
                Host one
                  ProxyJump two
                Host two
                  ProxyJump one
                """
        try await withHome(config) { home in
            let resolution = try await home.resolve()
            #expect(Set(resolution.jumpHosts.keys) == ["one", "two"])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aHostKeyAliasIsTheNameOfTheHost() async throws {
        let config =
            Self.target + """
                  HostKeyAlias Target.Alias
                  ProxyJump jump
                Host jump
                  HostName jump.example
                  HostKeyAlias jump.alias
                  Port 2200
                """
        try await withHome(config) { home in
            let resolution = try await home.resolve()
            #expect(resolution.target.name == "target.alias")
            #expect(resolution.target.knownHostsName == "target.alias")
            #expect(resolution.target.port == 22)
            #expect(resolution.jumpHosts["jump"]?.name == "jump.alias")
            #expect(resolution.jumpHosts["jump"]?.knownHostsName == "jump.alias")
            #expect(resolution.jumpHosts["jump"]?.port == 2200)
        }
    }

    @Test(.timeLimit(.minutes(1))) func theNameInKnownHostsHasThePortUnlessItIs22() async throws {
        let config =
            Self.target + """
                  ProxyJump carol@Jump.Example:2200,[2001:DB8::7]:2222
                """
        try await withHome(config) { home in
            let resolution = try await home.resolve()
            #expect(resolution.target.knownHostsName == "target.example")
            #expect(
                Set(resolution.jumpHosts.values.map(\.knownHostsName)) == [
                    "[jump.example]:2200", "[2001:db8::7]:2222",
                ])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aJumpHostThatCannotBeResolvedIsLeftOutAndNoPasswordIsStored() async throws {
        // `ssh` expands the token, and fails, only for the host of the block.
        let config =
            Self.target + """
                  ProxyJump broken,good
                Host broken
                  HostName %z
                """
        try await withHome(config) { home in
            let resolution = try await home.resolve()
            #expect(resolution.target.jumpHosts == ["broken", "good"])
            #expect(Set(resolution.jumpHosts.keys) == ["good"])
            let result = classPassword(resolution)
            #expect(result == .unknown)
            #expect(!result.mayAnswerFromKeychain)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aTargetThatCannotBeResolvedThrows() async throws {
        try await withHome("Host target\n  HostName %z\n") { home in
            let error = await #expect(throws: VFSError.self) { try await home.resolve() }
            guard case .other(domain: "ssh", code: 255, _) = error else {
                Issue.record("\(String(describing: error))")
                return
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["target", "jump"])
    func cancellingEndsSSHAndWhatItStarted(hanging: String) async throws {
        try await withHome(hangingConfig(hanging)) { home in
            let resolution = Task { try await home.resolve() }
            let pids = try await home.processIDs()
            resolution.cancel()
            let start = ContinuousClock.now
            await #expect(throws: VFSError.cancelled) { try await resolution.value }
            #expect(ContinuousClock.now - start < .seconds(2))
            await expectGone(pids)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aTargetThatHangsTimesOut() async throws {
        try await withHome(hangingConfig("target")) { home in
            await #expect(throws: VFSError.timedOut) { try await home.resolve(timeout: .seconds(1)) }
            await expectGone(try await home.processIDs())
        }
    }

    @Test(.timeLimit(.minutes(1))) func aJumpHostThatHangsIsLeftOut() async throws {
        try await withHome(hangingConfig("jump")) { home in
            let resolution = try await home.resolve(timeout: .seconds(1))
            #expect(resolution.target.jumpHosts == ["jump"])
            #expect(resolution.jumpHosts.isEmpty)
            await expectGone(try await home.processIDs())
        }
    }

    /// The `ssh -G` of `host` waits for a command, which first writes the ids of `ssh` and of itself to a file.
    private func hangingConfig(_ host: String) -> @Sendable (_ root: String) -> String {
        { root in
            """
            Match originalhost \(host) exec "echo $PPID $$ > \(root)/pids; exec sleep 60"
            \(Self.target)  ProxyJump jump
            """
        }
    }

    private func classPassword(_ resolution: SSHResolution) -> PromptClass {
        var classifier = PromptClassifier(
            target: resolution.target, jumpHosts: resolution.jumpHosts, authentication: .password)
        return classifier.classify(AskpassPrompt(text: Data(Self.password.utf8), hint: nil))
    }

    private func withHome(_ userConfig: String, _ body: (TemporaryHome) async throws -> Void) async throws {
        try await withHome({ _ in userConfig }, body)
    }

    private func withHome(
        _ userConfig: (_ root: String) -> String, _ body: (TemporaryHome) async throws -> Void
    ) async throws {
        let root = URL(filePath: NSTemporaryDirectory()).appending(path: String(UUID().uuidString.prefix(8)))
            .path(percentEncoded: false)
        try FileManager.default.createDirectory(
            atPath: "\(root)/home/.ssh", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try userConfig(root).write(toFile: "\(root)/home/.ssh/config", atomically: true, encoding: .utf8)
        let paths = try SSHRuntimePaths(runtimeDirectory: root, connection: UUID())
        let invocation = try SSHInvocation(spec: .ssh(host: "target"), paths: paths, homeDirectory: "\(root)/home")
        try invocation.configFile(knownHostsFile: "\(root)/known_hosts").write(to: paths.configFile)
        try await body(TemporaryHome(root: root, invocation: invocation))
    }
}

private struct TemporaryHome: Sendable {
    let root: String
    let invocation: SSHInvocation

    func resolve(timeout: Duration = .seconds(20)) async throws(VFSError) -> SSHResolution {
        let home = "\(root)/home"
        return try await invocation.resolveHosts(
            channel: .sftp, environment: ["HOME": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C"],
            homeDirectory: home, timeout: timeout)
    }

    /// Waits for the file that the hanging command writes.
    func processIDs() async throws -> [pid_t] {
        for _ in 0..<500 {
            let text = (try? String(contentsOfFile: "\(root)/pids", encoding: .utf8)) ?? ""
            let pids = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            if pids.count == 2, text.hasSuffix("\n") { return pids }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(nil as [pid_t]?, "the command of `Match exec` did not run")
    }
}

private func expectGone(_ pids: [pid_t]) async {
    for pid in pids { #expect(await hasEnded(pid, by: .now + .seconds(2)), "process \(pid) is still there") }
}
