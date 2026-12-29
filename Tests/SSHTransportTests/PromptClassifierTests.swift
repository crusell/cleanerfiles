import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// A row of `Fixtures/askpass/prompts.tsv`.
struct RecordedPrompt: CustomTestStringConvertible, Sendable {
    let hint: String?
    let user: String
    let host: String
    let expected: String
    let text: String

    var testDescription: String { "\(expected): \(text.prefix(60))" }

    static func all() throws -> [RecordedPrompt] {
        let file = String(decoding: try Fixtures.data("askpass/prompts.tsv"), as: UTF8.self)
        return try file.split(separator: "\n").dropFirst().map { line in
            let fields = line.split(separator: "\t").map(String.init)
            try #require(fields.count == 6, "\(line)")
            let account = fields[3].split(separator: "@").map(String.init)
            return RecordedPrompt(
                hint: fields[2] == "(unset)" ? nil : fields[2], user: account[0], host: account[1],
                expected: fields[4],
                text: try JSONDecoder().decode(String.self, from: Data(fields[5].utf8))
                    .replacing("<SPIKE>", with: "/spike"))
        }
    }
}

@Suite struct Unit_SSH_AskpassClassifier {
    static let fingerprint = "SHA256:RJYB06tU1mQzDMfBnQwjkrFOEBkiPl0SeRfVDO6knHg"
    static let hostKeyQuestion = """
        The authenticity of host 'host.example (192.0.2.1)' can't be established.
        ED25519 key fingerprint is: \(fingerprint)
        This key is not known by any other names.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?\u{20}
        """

    /// Reads what `ssh -G` prints, cut down to the lines that matter.
    static func resolved(lines: [String]) throws -> SSHResolvedHost {
        try #require(SSHResolvedHost(output: lines.joined(separator: "\n"), homeDirectory: "/home/a"))
    }

    static func resolved(
        _ user: String = "alice", _ host: String = "host.example", _ others: String...
    ) throws -> SSHResolvedHost {
        try resolved(lines: ["user \(user)", "hostname \(host)", "identityfile /keys/id"] + others)
    }

    static func classifier(authentication: SSHAuthentication = .password) throws -> PromptClassifier {
        PromptClassifier(target: try resolved(), authentication: authentication)
    }

    static func prompt(_ text: String, hint: String? = nil) -> AskpassPrompt {
        AskpassPrompt(text: Data(text.utf8), hint: hint.map { Data($0.utf8) })
    }

    @Test(arguments: try RecordedPrompt.all())
    func aRecordedPromptHasItsClass(_ row: RecordedPrompt) throws {
        let target = try Self.resolved(row.user, row.host, "identityfile /spike/state/enc")
        var classifier = PromptClassifier(target: target, authentication: .password)
        let result = classifier.classify(Self.prompt(row.text, hint: row.hint))
        switch row.expected {
        case "password": #expect(result == .password)
        case "key-passphrase": #expect(result == .keyPassphrase(path: "/spike/state/enc"))
        case "one-time-code": #expect(result == .oneTimeCode)
        case "security-key-pin": #expect(result == .securityKeyPIN)
        case "refused-host-key": #expect(result == .refusedHostKey)
        case "notice": #expect(result == .notice)
        case "unknown": #expect(result == .unknown)
        case "host-key":
            guard case .hostKey(let question) = result else {
                Issue.record("\(result)")
                return
            }
            #expect(question.keyType == "ED25519")
            #expect(row.text.contains("The authenticity of host '\(question.host)' can't"))
            #expect(row.text.contains("ED25519 key fingerprint is: \(question.fingerprint)\n"))
        default: Issue.record("The file has an unknown class")
        }
    }

    @Test func theFileHasEveryClass() throws {
        #expect(
            Set(try RecordedPrompt.all().map(\.expected)) == [
                "password", "key-passphrase", "one-time-code", "security-key-pin", "host-key", "refused-host-key",
                "notice", "unknown",
            ])
    }

    @Test(arguments: [
        // A server's text always has the account in front.
        "(alice@host.example) bob@other.example's password: ",
        "(alice@host.example) alice@host.example's password: ",
        "(alice@host.example) Enter passphrase for key '/keys/id': ",
        "(alice@host.example) PASSWORD: ",
        "(alice@host.example) Password",
        "(alice@host.example) Password: \n",
        "(alice@host.example)  Password: ",
        // Another host or user, for example a jump host.
        "bob@jump.example's password: ",
        "alice@jump.example's password: ",
        "bob@host.example's password: ",
        "(bob@jump.example) Password: ",
        "(bob@jump.example) Verification code: ",
        // Something before or after the form.
        "alice@host.example's password: x",
        "alice@host.example's password: \n",
        "alice@host.example's password:",
        " alice@host.example's password: ",
        "x\nalice@host.example's password: ",
        "alice@host.example's password: alice@host.example's password: ",
        "Enter passphrase for key '/keys/id': x",
        "Enter passphrase for key '/keys/other': ",
        "Enter PIN for ED25519-SK key /keys/other: ",
        "Enter PIN for a b key /keys/id: ",
        "x\n" + Unit_SSH_AskpassClassifier.hostKeyQuestion,
        "Password: ",
        "",
    ])
    func anythingElseIsUnknown(_ text: String) throws {
        var classifier = try Self.classifier()
        #expect(classifier.classify(Self.prompt(text)) == .unknown)
    }

    @Test func aPromptThatIsNotUTF8IsUnknown() throws {
        var classifier = try Self.classifier()
        let text = Data("(alice@host.example) ".utf8) + [0xFF]
        #expect(classifier.classify(AskpassPrompt(text: text, hint: nil)) == .unknown)
    }

    /// Strings compare equal when only the composition of a letter differs, but the bytes name another account.
    @Test func theAccountIsComparedByBytes() throws {
        var classifier = PromptClassifier(target: try Self.resolved("ren\u{E9}"), authentication: .password)
        #expect(classifier.classify(Self.prompt("rene\u{301}@host.example's password: ")) == .unknown)
        #expect(classifier.classify(Self.prompt("ren\u{E9}@host.example's password: ")) == .password)
    }

    @Test(arguments: ["Password: ", "Password:"])
    func aPasswordFromTheServersOwnQuestionIsOnlyTheFirst(_ words: String) throws {
        let question = Self.prompt("(alice@host.example) \(words)")
        for earlier in [
            question, Self.prompt("(alice@host.example) Code: "), Self.prompt("bob@jump.example's password: "),
        ] {
            var classifier = try Self.classifier()
            _ = classifier.classify(earlier)
            #expect(classifier.classify(question) == .unknown)
        }
        let withoutSecret = [
            Self.prompt(Self.hostKeyQuestion), Self.prompt("Please type 'yes', 'no' or the fingerprint: "),
            Self.prompt("Touch your key", hint: "none"),
        ]
        for earlier in withoutSecret {
            var classifier = try Self.classifier()
            _ = classifier.classify(earlier)
            #expect(classifier.classify(question) == .password)
        }
    }

    @Test(arguments: [SSHAuthentication.agent, .key, .askEachTime], ["Password: ", "Password:"])
    func theServersOwnQuestionIsAPasswordOnlyWithPasswordAuthentication(
        _ authentication: SSHAuthentication, _ words: String
    ) throws {
        var classifier = try Self.classifier(authentication: authentication)
        #expect(classifier.classify(Self.prompt("(alice@host.example) \(words)")) == .unknown)
    }

    @Test func anUnexpectedHintMakesEveryFormUnknown() throws {
        for text in ["alice@host.example's password: ", "Enter passphrase for key '/keys/id': ", Self.hostKeyQuestion] {
            for hint in ["", "confirm", "None"] {
                var classifier = try Self.classifier()
                #expect(classifier.classify(Self.prompt(text, hint: hint)) == .unknown)
            }
            var classifier = try Self.classifier()
            #expect(classifier.classify(Self.prompt(text, hint: "none")) == .notice)
        }
    }

    @Test func aJumpHostWithAnotherAccountLeavesTheTargetsPassword() throws {
        var classifier = PromptClassifier(
            target: try Self.resolved("alice", "host.example", "proxyjump bob@jump,carol@second"),
            jumpHosts: [
                "bob@jump": try Self.resolved("bob", "jump.example"),
                "carol@second": try Self.resolved("carol", "second.example"),
            ],
            authentication: .password)
        #expect(classifier.classify(Self.prompt("bob@jump.example's password: ")) == .unknown)
        #expect(classifier.classify(Self.prompt("alice@host.example's password: ")) == .password)
    }

    /// Lines that `ssh -G` prints for the target, and for each jump host.
    static let sameAccountProxies: [([String], [String: [String]])] = [
        (["proxyjump jump"], ["jump": ["user alice", "hostname host.example"]]),
        (["proxyjump jump"], ["jump": ["user alice", "hostname x", "hostkeyalias host.example"]]),
        (["proxyjump jump"], [:]),
        (["proxyjump jump"], ["jump": ["user bob", "hostname jump", "proxyjump first"]]),
        (["proxyjump jump"], ["jump": ["user bob", "hostname jump", "proxycommand ssh -W %h:%p first"]]),
        (["proxycommand ssh -W %h:%p jump"], [:]),
        (["proxyjump %r@%h:2200"], ["%r@%h:2200": ["user %r", "hostname %h"]]),
        // `ssh` runs the jump through the shell, which replaces these.
        (["proxyjump $ADMIN@host.example"], ["$ADMIN@host.example": ["user $ADMIN", "hostname host.example"]]),
        (["proxyjump al\\ice@host.example"], ["al\\ice@host.example": ["user al\\ice", "hostname host.example"]]),
    ]

    /// The prompts of both are the same, or it is not known whether they are.
    @Test(arguments: sameAccountProxies)
    func aProxyThatMayAskForTheSameAccountMakesThePasswordUnknown(
        _ target: [String], _ jumpHosts: [String: [String]]
    ) throws {
        let jumps = try jumpHosts.mapValues { try Self.resolved(lines: $0) }
        let resolved = try Self.resolved(
            lines: ["user alice", "hostname host.example", "identityfile /keys/id"] + target)
        for text in [
            "alice@host.example's password: ", "(alice@host.example) Password: ", "(alice@host.example) Code: ",
        ] {
            var classifier = PromptClassifier(target: resolved, jumpHosts: jumps, authentication: .password)
            #expect(classifier.classify(Self.prompt(text)) == .unknown)
        }
        // The passphrase goes to `ssh` on this Mac, not to a host.
        var classifier = PromptClassifier(target: resolved, jumpHosts: jumps, authentication: .password)
        #expect(
            classifier.classify(Self.prompt("Enter passphrase for key '/keys/id': "))
                == .keyPassphrase(path: "/keys/id"))
    }

    @Test func theHostKeyQuestionGivesHostTypeAndFingerprint() throws {
        var classifier = try Self.classifier()
        #expect(
            classifier.classify(Self.prompt(Self.hostKeyQuestion))
                == .hostKey(
                    HostKeyQuestion(
                        host: "host.example (192.0.2.1)", keyType: "ED25519", fingerprint: Self.fingerprint)))
    }

    static let unreadable: [(String, String)] = [
        (" key fingerprint is: ", " key fingerprint is "),
        ("SHA256:R", "MD5:R"),
        ("SHA256:R", "SHA512:R"),
        ("SHA256:R", "SHA256:"),
        ("SHA256:R", "SHA256:RR"),
        ("SHA256:R", "SHA256:\u{E9}"),
        ("SHA256:R", "SHA256:!"),
        ("ED25519 key", "key"),
        ("ED25519 key", "ED 25519 key"),
        ("' can't be established.", ""),
        ("[fingerprint])? ", "[fingerprint])? x"),
        ("[fingerprint])? ", "[fingerprint])?"),
        ("This key is not", "RSA key fingerprint is: \(fingerprint)\nThis key is not"),
    ]

    @Test(arguments: unreadable)
    func aHostKeyQuestionThatCannotBeReadIsRefused(_ part: String, _ replacement: String) throws {
        let text = Self.hostKeyQuestion.replacing(part, with: replacement)
        #expect(text != Self.hostKeyQuestion)
        var classifier = try Self.classifier()
        #expect(classifier.classify(Self.prompt(text)) == .refusedHostKey)
    }

    @Test func onlyAPasswordAndAPassphraseMayComeFromTheKeychain() {
        #expect(PromptClass.password.mayAnswerFromKeychain)
        #expect(PromptClass.keyPassphrase(path: "/k").mayAnswerFromKeychain)
        let question = HostKeyQuestion(host: "h", keyType: "RSA", fingerprint: Self.fingerprint)
        for other: PromptClass in [
            .hostKey(question), .refusedHostKey, .securityKeyPIN, .oneTimeCode, .notice, .unknown,
        ] {
            #expect(!other.mayAnswerFromKeychain)
        }
    }

    @Test func aHostWithoutUserOrNameIsNotResolved() {
        #expect(SSHResolvedHost(output: "user alice\nport 22", homeDirectory: "/h") == nil)
        #expect(SSHResolvedHost(output: "hostname a\nport 22", homeDirectory: "/h") == nil)
    }

    @Test func capitalsInAnIPv6AddressAreNotInThePrompts() throws {
        #expect(try Self.resolved("a", "2001:DB8::1").name == "2001:db8::1")
    }

    @Test func pathsOfKeysAreReadAsSSHNamesThem() throws {
        let host = try Self.resolved(
            "a", "b", "identityfile ~/.ssh/id_rsa", "identityfile /k/100%% me", "identityfile ~/%r",
            "identityfile ~bob/key")
        #expect(host.keyPaths == ["/keys/id", "/home/a/.ssh/id_rsa", "/k/100% me", "~bob/key"])
    }

    @Test(arguments: [
        ("jump", ["--", "jump"]),
        ("jump:22", ["-p", "22", "--", "jump"]),
        ("a+b@jump", ["-l", "a+b", "--", "jump"]),
        ("a@b@jump:22", ["-l", "a@b", "-p", "22", "--", "jump"]),
        ("[2001:db8::1]", ["--", "2001:db8::1"]),
        ("ops@[2001:db8::1]:2200", ["-l", "ops", "-p", "2200", "--", "2001:db8::1"]),
        ("ssh://ops@jump:22", ["--", "ssh://ops@jump:22"]),
    ])
    func aJumpHostIsSplitIntoArguments(_ jumpHost: String, _ arguments: [String]) throws {
        let ssh = try Unit_SSH_Arguments.invocation(.ssh(host: "h"))
        let start = ["/usr/bin/ssh", "-G", "-N", "-F", try Unit_SSH_Arguments.paths().configFile]
        #expect(ssh.resolve(jumpHost: jumpHost) == start + arguments)
    }

    #if os(macOS)
        @Test func sshItselfResolvesTheNames() throws {
            try SSHGProbe.run { probe in
                try probe.writeUserConfig(
                    """
                    Host files
                      HostName Files.Example.com
                      User from-config
                      ProxyJump jump,root@second:2200
                    Host pinned
                      HostKeyAlias Pinned.Name
                      ProxyCommand nc %h %p
                    Host jump
                      HostName jump.example.com
                      User ops
                      ProxyJump [2001:DB8::1]:2200
                    Match sessiontype none host pinned,jump.example.com
                      IdentityFile /only/without/session
                    """)
                func read(_ arguments: [String]) throws -> SSHResolvedHost {
                    try #require(
                        SSHResolvedHost(output: try probe.read(arguments).output, homeDirectory: probe.home))
                }
                let key = "\(probe.home)/100% my key"
                let ssh = try Unit_SSH_Arguments.prepare(
                    probe,
                    .ssh(
                        host: "files", port: 2222, authentication: .key, keyPath: key
                    ))
                for channel in SSHMasterChannel.allCases {
                    let target = try read(ssh.resolve(channel))
                    #expect(target.user == "from-config")
                    #expect(target.name == "files.example.com")
                    #expect(target.keyPaths == [key])
                    #expect(target.jumpHosts == ["jump", "root@second:2200"])
                    #expect(!target.hasUnknownProxy)
                }

                let jump = try read(ssh.resolve(jumpHost: "jump"))
                #expect(jump.user == "ops")
                #expect(jump.name == "jump.example.com")
                #expect(jump.jumpHosts == ["[2001:DB8::1]:2200"])
                #expect(jump.keyPaths.contains("/only/without/session"))
                #expect(try read(ssh.resolve(jumpHost: jump.jumpHosts[0])).name == "2001:db8::1")
                let second = try read(ssh.resolve(jumpHost: "root@second:2200"))
                #expect(second.user == "root")
                #expect(second.name == "second")

                let pinnedHost = try Unit_SSH_Arguments.prepare(probe, .ssh(host: "pinned", user: "bob"))
                for channel in SSHMasterChannel.allCases {
                    let pinned = try read(pinnedHost.resolve(channel))
                    #expect(pinned.user == "bob")
                    // The master has a session, so a `Match sessiontype none` is not for it.
                    #expect(!pinned.keyPaths.contains("/only/without/session"))
                    #expect(pinned.name == "pinned.name")
                    #expect(pinned.jumpHosts.isEmpty)
                    #expect(pinned.hasUnknownProxy)
                }
            }
        }
    #endif
}
