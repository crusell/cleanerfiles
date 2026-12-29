import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// First contact, changed keys and the sources of trust against `sshd-main` (security.md sections 6.1 to 6.3). It
/// switches no proxy, so a plain `swift test` changes nothing on the servers; `Fault_SSH_HostKey` does that.
@Suite(.serialized, .tags(.ssh), .requires(.sshMain), .timeLimit(.minutes(2)), .serverEvidence("sshd-main"))
struct Integration_SSH_HostKey {
    /// A source of the user's config that would make `ssh` trust the key of the server without a question.
    enum SilentSource: CaseIterable, Sendable {
        case globalKnownHostsFile, knownHostsCommand, noAuthenticationForLocalhost, verifyHostKeyDNS
    }

    // MARK: First contact

    @Test(arguments: [nil, "Application Süpport"])
    func trustStoresTheShownKeyAndConnects(folder: String?) async throws {
        let spec = try server()
        try await withSSHTestConnection(knownHostsFolder: folder) { test in
            let prompts = try trusting()
            try await test.transport.connect(spec, prompts: prompts)

            let request = try #require(prompts.hostKeyRequests.first)
            #expect(prompts.hostKeyRequests.count == 1)
            #expect(request.state == .unknown)
            #expect(try knownHostsName(TestEndpoints.sshMain) == "[\(request.host)]:\(request.port)")
            #expect(request.keyType == "ED25519")
            #expect(prompts.notSaved == [])

            let stored = try await keyFingerprints(of: test.knownHosts.path)
            #expect(stored.map(\.fingerprint) == [request.fingerprint])
            #expect(try stored.map(\.name) == [knownHostsName(TestEndpoints.sshMain)])
            #expect(stored.map(\.type) == ["(ED25519)"])
            let attributes = try FileManager.default.attributesOfItem(atPath: test.knownHosts.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
            let entries = try await test.knownHosts.list()
            #expect(entries.map(\.fingerprint) == [request.fingerprint])
            let trustedAt = try #require(entries.first?.trustedAt)
            #expect(abs(trustedAt.timeIntervalSinceNow) < 60)

            try await expectEcho(on: test)
            await test.transport.disconnect()
            let again = try trusting()
            try await test.transport.connect(spec, prompts: again)
            #expect(again.hostKeyRequests == [])
        }
    }

    @Test func connectOnceSavesNothingAndAsksAgain() async throws {
        let spec = try server()
        let password = try #require(TestEndpoints.password)
        try await withSSHTestConnection { test in
            let other = "# a comment\nother.test \(try publicKey("id_rsa"))\n"
            try write(other, to: test.knownHosts.path)
            let prompts = ScriptedPrompts(reply: { _ in password }, decide: { _ in .connectOnce })
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.hostKeyRequests.map(\.state) == [.unknown])
            #expect(prompts.notSaved == [])
            try await expectEcho(on: test)
            #expect(try content(test.knownHosts.path) == other)
            #expect(test.runtimeFiles.contains { $0.hasPrefix("k") })

            await test.transport.disconnect()
            #expect(test.runtimeFiles == [])
            #expect(try content(test.knownHosts.path) == other)
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.hostKeyRequests.count == 2)
        }
    }

    @Test(
        .enabled("the log of the server needs the compose servers") {
            TestEndpoints.current.value(for: "CFM_TEST_RUNTIME") == "compose"
        })
    func cancelRejectsTheKeyAndNoAuthenticationReachesTheServer() async throws {
        let user = randomUser()
        let spec = try ConnectionSpec.testServer(TestEndpoints.sshMain, user: user)
        try await expectNoAuthenticationAttempt(by: user, at: TestEndpoints.sshMain, log: "sshd-main") {
            try await withSSHTestConnection { test in
                let prompts = ScriptedPrompts(reply: { _ in "wrong" }, decide: { _ in .cancel })
                await #expect(throws: VFSError.hostKeyRejected) {
                    try await test.transport.connect(spec, prompts: prompts)
                }
                #expect(prompts.hostKeyRequests.map(\.state) == [.unknown])
                #expect(prompts.questions == [])
                let stored = try content(test.knownHosts.path)
                #expect(stored == "")
            }
        }
    }

    // MARK: Changed key

    @Test func aChangedKeyInTheAppsFileIsKeptOrReplaced() async throws {
        let spec = try server()
        let password = try #require(TestEndpoints.password)
        let old = try await fingerprint(ofPublicKey: "id_rsa")
        try await withSSHTestConnection { test in
            let planted = "\(try knownHostsName(TestEndpoints.sshMain)) \(try publicKey("id_rsa"))\n"
            try write(planted, to: test.knownHosts.path)

            let refusing = ScriptedPrompts(reply: { _ in password }, decide: { _ in .cancel })
            await #expect(throws: VFSError.hostKeyRejected) {
                try await test.transport.connect(spec, prompts: refusing)
            }
            #expect(
                refusing.hostKeyRequests.map(\.state) == [
                    .changed(
                        TrustedHostKey(
                            fingerprint: old, trustedAt: nil, file: test.knownHosts.path, line: 1, isReplaceable: true))
                ])
            #expect(refusing.questions == [])
            #expect(try content(test.knownHosts.path) == planted)

            let replacing = ScriptedPrompts(reply: { _ in password }, decide: { _ in .replace })
            try await test.transport.connect(spec, prompts: replacing)
            let offered = try #require(replacing.hostKeyRequests.first).fingerprint
            #expect(replacing.hostKeyRequests.count == 1)
            #expect(try await test.knownHosts.list().map(\.fingerprint) == [offered])
            #expect(try await keyFingerprints(of: test.knownHosts.path).map(\.type) == ["(ED25519)"])
            try await expectEcho(on: test)
        }
    }

    /// No `ssh` runs while this question is open. The handler never answers, not even when it is cancelled.
    @Test func disconnectEndsTheQuestionAboutAChangedKey() async throws {
        let held = Recorder<CheckedContinuation<Void, Never>>()
        defer { for question in held.values { question.resume() } }
        let (opened, continuation) = AsyncStream.makeStream(of: Void.self)
        let prompts = ScriptedPrompts(decide: { _ in
            await withCheckedContinuation {
                held.append($0)
                continuation.yield()
            }
            return .replace
        })
        let spec = try server()
        try await withSSHTestConnection { test in
            let planted = "\(try knownHostsName(TestEndpoints.sshMain)) \(try publicKey("id_rsa"))\n"
            try write(planted, to: test.knownHosts.path)
            let login = Task { try await test.transport.connect(spec, prompts: prompts) }
            for await _ in opened { break }

            let start = ContinuousClock.now
            await test.transport.disconnect()
            await #expect(throws: VFSError.cancelled) { try await login.value }
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(test.runtimeFiles == [])
            #expect(try content(test.knownHosts.path) == planted)
        }
    }

    @Test func aChangedKeyInTheUsersFileIsNotReplaced() async throws {
        let spec = try server()
        let password = try #require(TestEndpoints.password)
        let old = try await fingerprint(ofPublicKey: "id_rsa")
        try await withSSHTestConnection { test in
            let userFile = "\(test.home)/.ssh/known_hosts"
            let planted = "\(try knownHostsName(TestEndpoints.sshMain)) \(try publicKey("id_rsa"))\n"
            try write(planted, to: userFile)
            try write("# a comment\n", to: test.knownHosts.path)

            let prompts = ScriptedPrompts(reply: { _ in password }, decide: { _ in .replace })
            await #expect(throws: VFSError.hostKeyRejected) {
                try await test.transport.connect(spec, prompts: prompts)
            }
            #expect(
                prompts.hostKeyRequests.map(\.state) == [
                    .changed(
                        TrustedHostKey(
                            fingerprint: old, trustedAt: nil, file: userFile, line: 1, isReplaceable: false))
                ])
            #expect(prompts.questions == [])
            #expect(try content(userFile) == planted)
            #expect(try content(test.knownHosts.path) == "# a comment\n")
        }
    }

    // MARK: Sources that the app does not show

    /// The options of security.md section 6.1 that are forced for this.
    @Test(arguments: SilentSource.allCases)
    func theUsersConfigTrustsNoKeyByItself(source: SilentSource) async throws {
        let key = try await storedKey()
        try await withSSHTestConnection { test in
            let other = "\(test.root)/other_hosts"
            try write(key, to: other)
            let line =
                switch source {
                case .globalKnownHostsFile: "GlobalKnownHostsFile \(other)"
                case .knownHostsCommand: "KnownHostsCommand /bin/cat \(other)"
                case .noAuthenticationForLocalhost: "NoHostAuthenticationForLocalhost yes"
                case .verifyHostKeyDNS: "VerifyHostKeyDNS yes"
                }
            try appendToConfig("  \(line)\n", of: test)
            // Without our options it works, so the test can fail. Not for DNS: there is no record for this address.
            if source != .verifyHostKeyDNS {
                #expect(try await trustsWithoutOurOptions("Host *", line, on: test))
            }
            try await expectAQuestion(on: test, try server())
        }
    }

    #if os(macOS)
        /// `ssh` asks for the type of the known key first, and for its own favourite when that key is gone. The server
        /// is `sshd -i` as the proxy command, because no test server has two host keys.
        @Test func replaceWorksWhenTheServerHasAKeyOfAnotherTypeToo() async throws {
            try await withSSHTestConnection { test in
                for (name, type) in [("new_rsa", "rsa"), ("new_ed25519", "ed25519")] {
                    let made = try await tool(
                        ["-q", "-t", type, "-N", "", "-f", "\(test.root)/\(name)"], [:],
                        program: URL(filePath: "/usr/bin/ssh-keygen"))
                    try #require(made.status == 0)
                }
                try write(
                    "HostKey \(test.root)/new_rsa\nHostKey \(test.root)/new_ed25519\nPidFile none\nUsePAM no\n",
                    to: "\(test.root)/sshd_config")
                try appendToConfig("  ProxyCommand /usr/sbin/sshd -i -f \(test.root)/sshd_config\n", of: test)
                try write("two.test \(try publicKey("id_rsa"))\n", to: test.knownHosts.path)

                let prompts = ScriptedPrompts(decide: { $0.state == .unknown ? .trust : .replace })
                // No login: the key is what counts here, and `ssh` saves it before that.
                await #expect(throws: VFSError.self) {
                    try await test.transport.connect(
                        .ssh(host: "two.test", port: 22, user: randomUser(), authentication: .password),
                        prompts: prompts)
                }
                #expect(prompts.hostKeyRequests.map(\.keyType) == ["RSA", "ED25519"])
                let expected = try await keyFingerprints(of: "\(test.root)/new_ed25519.pub").map(\.fingerprint)
                #expect(try await test.knownHosts.list().map(\.fingerprint) == expected)
            }
        }

        /// Apple's `ssh` only: any key behind a proxy command is taken.
        @Test func theUsersProxyCommandNeedsTheKeyToo() async throws {
            try await withSSHTestConnection { test in
                let proxy = "ProxyCommand /usr/bin/nc %h %p"
                let line = "NoHostAuthenticationForProxyCommand yes"
                try appendToConfig("  \(proxy)\n  \(line)\n", of: test)
                #expect(try await trustsWithoutOurOptions("Host *", "\(proxy)\n  \(line)", on: test))
                try await expectAQuestion(on: test, try server())
            }
        }

        /// The way to the server can print all of ssh's text about a changed key but the last line, which `ssh` adds
        /// after the user's no. The proxy command stands for the banner of a jump host here.
        @Test func aRefusalDoesNotCompleteAnImitationOfAChangedKey() async throws {
            try await withSSHTestConnection { test in
                let name = try knownHostsName(TestEndpoints.sshMain)
                let text = Unit_SSH_ChangedHostKey.lines(
                    file: "/etc/ssh/ssh_known_hosts", line: "1000000", name: name)
                // So that the text is one that would be taken.
                try #require(ChangedHostKey(standardError: Data(text.joined().utf8)) != nil)
                let file = "\(test.root)/imitation"
                try write(text.dropLast().joined(), to: file)
                let proxy = "/bin/sh -c '/bin/cat \(file) >&2; exec /usr/bin/nc %h %p'"
                try appendToConfig("  ProxyCommand \(proxy)\n", of: test)
                try await expectAQuestion(on: test, try server())
            }
        }

        /// `-J` is a proxy command as well. The bastion is trusted, and the key of the server behind it is still asked.
        @Test(.requires(.sshBastion)) func theServerBehindAJumpHostNeedsTheKeyToo() async throws {
            let password = try #require(TestEndpoints.password)
            let user = try #require(TestEndpoints.user)
            let bastion = try #require(TestEndpoints.sshBastion).split(separator: ":")
            try await withSSHTestConnection { test in
                let line = "NoHostAuthenticationForProxyCommand yes"
                try appendToConfig("  \(line)\n", of: test)
                #expect(
                    try await trustsWithoutOurOptions(
                        "Host sshd-inner", line, on: test,
                        arguments: ["-J", "\(user)@\(bastion[0]):\(bastion[1])", "\(user)@sshd-inner"]))

                let prompts = ScriptedPrompts(
                    reply: { _ in password }, decide: { $0.host == "sshd-inner" ? .cancel : .trust })
                await #expect(throws: VFSError.hostKeyRejected) {
                    try await test.transport.connect(Route.jumpHost.spec(), prompts: prompts)
                }
                #expect(prompts.hostKeyRequests.map(\.host) == [String(bastion[0]), "sshd-inner"])
                #expect(prompts.hostKeyRequests.map(\.state) == [.unknown, .unknown])
            }
        }
    #endif

    // MARK: A file that cannot be written

    @Test(.enabled("root can write every file") { getuid() != 0 })
    func aKeyThatCannotBeSavedIsReported() async throws {
        let spec = try server()
        let endpoint = try #require(TestEndpoints.sshMain)
        try await withSSHTestConnection(knownHostsFolder: "locked") { test in
            let folder = "\(test.root)/locked"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            try write("# a comment\n", to: test.knownHosts.path)
            try setMode(0o400, of: test.knownHosts.path)
            try setMode(0o500, of: folder)
            // So that the folder can be removed.
            defer {
                try? setMode(0o700, of: folder)
                try? setMode(0o600, of: test.knownHosts.path)
            }

            let prompts = try trusting()
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.notSaved == [endpoint])
            try await expectEcho(on: test)
            #expect(try content(test.knownHosts.path) == "# a comment\n")
        }
    }

    // MARK: Time

    @Test func theTimeForTheAnswerAboutTheKeyDoesNotCount() async throws {
        let password = try #require(TestEndpoints.password)
        let prompts = ScriptedPrompts(
            reply: { _ in password },
            decide: { _ in
                try? await Task.sleep(for: .seconds(4))
                return .trust
            })
        try await withSSHTestConnection(loginTimeLimit: .seconds(3)) { test in
            try await test.transport.connect(try server(), prompts: prompts)
            #expect(prompts.hostKeyRequests.count == 1)
        }
    }

    /// Longer than the 20 s of `ConnectTimeout`. Behind a jump host the master waits for the banner of the server
    /// while the jump host's `ssh` asks.
    @Test(.requires(.sshBastion), arguments: Route.allCases)
    func anAnswerMayTakeLongerThanTheConnectTimeout(route: Route) async throws {
        let password = try #require(TestEndpoints.password)
        let prompts = ScriptedPrompts(
            reply: { _ in password },
            decide: { request in
                if request.host != "sshd-inner" { try? await Task.sleep(for: .seconds(22)) }
                return .trust
            })
        try await withSSHTestConnection { test in
            try await test.transport.connect(route.spec(), prompts: prompts)
            #expect(prompts.hostKeyRequests.count == route.processesInGroup)
        }
    }

    // MARK: Jump host

    @Test(.requires(.sshBastion), arguments: [true, false])
    func connectOnceForOneHopAndTrustForTheOtherSavesOneKey(isBastionOnce: Bool) async throws {
        let password = try #require(TestEndpoints.password)
        let bastion = try #require(TestEndpoints.sshBastion)
        let bastionHost = String(bastion.prefix { $0 != ":" })
        let once = isBastionOnce ? bastionHost : "sshd-inner"
        let trusted = isBastionOnce ? "sshd-inner" : try knownHostsName(bastion)
        try await withSSHTestConnection { test in
            let prompts = ScriptedPrompts(
                reply: { _ in password }, decide: { $0.host == once ? .connectOnce : .trust })
            try await test.transport.connect(Route.jumpHost.spec(), prompts: prompts)
            #expect(prompts.hostKeyRequests.map(\.host) == [bastionHost, "sshd-inner"])
            #expect(prompts.notSaved == [])
            try await expectEcho(on: test)
            #expect(try await test.knownHosts.list().map(\.hostPattern) == [trusted])
        }
    }

    /// A `ProxyCommand` can run an `ssh` of its own, which asks through us but does not get our files. It would save the
    /// key for good after "connect once", so that answer refuses the key. The key of the server is still ours to keep
    /// out of every file.
    @Test(.requires(.sshBastion)) func connectOnceIsRefusedOnlyForAnSSHThatIsNotOurs() async throws {
        let password = try #require(TestEndpoints.password)
        let user = try #require(TestEndpoints.user)
        let bastion = try #require(TestEndpoints.sshBastion).split(separator: ":")
        try await withSSHTestConnection { test in
            let innerFile = "\(test.root)/inner_hosts"
            try appendToConfig(
                """
                  ProxyCommand /usr/bin/ssh -F /dev/null -o IdentityAgent=none -o IdentitiesOnly=yes \
                -i \(try test.key("id_ed25519")) -o UserKnownHostsFile=\(innerFile) \
                -o GlobalKnownHostsFile=/dev/null -W %h:%p -p \(bastion[1]) \(user)@\(bastion[0])

                """, of: test)
            let spec = ConnectionSpec.ssh(host: "sshd-inner", port: 22, user: user, authentication: .password)
            let refused = ScriptedPrompts(reply: { _ in password }, decide: { _ in .connectOnce })
            await #expect(throws: VFSError.hostKeyRejected) {
                try await test.transport.connect(spec, prompts: refused)
            }
            #expect(refused.hostKeyRequests.map(\.host) == [String(bastion[0])])
            #expect((try? content(innerFile)) ?? "" == "")
            #expect(try content(test.knownHosts.path) == "")

            let prompts = ScriptedPrompts(
                reply: { _ in password }, decide: { $0.host == "sshd-inner" ? .connectOnce : .trust })
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.hostKeyRequests.map(\.host) == [String(bastion[0]), "sshd-inner"])
            try await expectEcho(on: test)
            #expect(try content(test.knownHosts.path) == "")
        }
    }

    // MARK: Helpers

    private func server() throws -> ConnectionSpec { try .testServer(TestEndpoints.sshMain) }

    private func trusting() throws -> ScriptedPrompts { answering(try #require(TestEndpoints.password)) }

    private func expectEcho(on test: SSHTestConnection) async throws {
        let channel = try await test.transport.openExec("echo in")
        #expect(try await channel.readToEnd() == Data("in\n".utf8))
        #expect(await channel.close() == 0)
    }

    /// The first question is about an unknown key, and no is an answer to it.
    private func expectAQuestion(on test: SSHTestConnection, _ spec: ConnectionSpec) async throws {
        let prompts = ScriptedPrompts(decide: { _ in .cancel })
        await #expect(throws: VFSError.hostKeyRejected) {
            try await test.transport.connect(spec, prompts: prompts)
        }
        #expect(prompts.hostKeyRequests.map(\.state) == [.unknown])
        #expect(try content(test.knownHosts.path) == "")
    }

    /// Whether `ssh` accepts the key without a question when `line` of a user's config is all there is, in a block of
    /// `host`. It logs in with a key of the test servers, and reads no file of the real `~/.ssh`.
    private func trustsWithoutOurOptions(
        _ host: String, _ line: String, on test: SSHTestConnection, arguments: [String]? = nil
    ) async throws -> Bool {
        let config = "\(test.root)/control"
        // The first value wins. A jump host's ssh reads this file too, and takes the key of the bastion as new.
        try write(
            """
            \(host)
              \(line)
              StrictHostKeyChecking yes
            Host *
              StrictHostKeyChecking accept-new
              UserKnownHostsFile \(test.root)/control_hosts
              GlobalKnownHostsFile /dev/null
              BatchMode yes
              ConnectTimeout 10
              IdentityAgent none
              IdentitiesOnly yes
              IdentityFile \(try test.key("id_ed25519"))

            """, to: config)
        let endpoint = try #require(TestEndpoints.sshMain).split(separator: ":")
        let user = try #require(TestEndpoints.user)
        let target = arguments ?? ["-p", String(endpoint[1]), "\(user)@\(endpoint[0])"]
        let run = try await tool(
            ["-F", config] + target + ["true"], ["LC_ALL": "C", "HOME": test.home],
            program: URL(filePath: "/usr/bin/ssh"))
        return run.status == 0
    }

    /// The line that `ssh` stores for the server.
    private func storedKey() async throws -> String {
        var line = ""
        try await withSSHTestConnection { test in
            try await test.transport.connect(try server(), prompts: try trusting())
            line = try content(test.knownHosts.path)
        }
        try #require(!line.isEmpty)
        return line
    }

    /// Type and key of a key of the test servers, as a known-hosts line has them.
    private func publicKey(_ name: String) throws -> String {
        let directory = try #require(TestEndpoints.keyDirectory)
        let fields = try content("\(directory)/\(name).pub").split { $0.isWhitespace }
        try #require(fields.count >= 2)
        return "\(fields[0]) \(fields[1])"
    }

    private func fingerprint(ofPublicKey name: String) async throws -> String {
        let directory = try #require(TestEndpoints.keyDirectory)
        return try #require(try await keyFingerprints(of: "\(directory)/\(name).pub").first).fingerprint
    }

    private func appendToConfig(_ text: String, of test: SSHTestConnection) throws {
        let path = "\(test.home)/.ssh/config"
        try write(try content(path) + text, to: path)
    }

    private func content(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

    /// Mode 0600, as `ssh` wants a config file and a known-hosts file of ours has.
    private func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(filePath: path))
        try setMode(0o600, of: path)
    }

    private func setMode(_ mode: Int, of path: String) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }
}
