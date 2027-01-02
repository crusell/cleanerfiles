import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

@Suite(.tags(.unit, .ssh)) struct Unit_SSH_Arguments {
    private static let control = "/run/cfm/c0f8b2c4d1e3a4b5"
    private static let config = "/run/cfm/f0f8b2c4d1e3a4b5"
    static let home = "/Users/anna"
    private static let knownHosts =
        "/Users/anna/Library/Application Support/org.crusell.cleanerfiles/known_hosts"
    private static let key = "/Users/anna/.ssh/id_work"
    static let keyOptions = [
        "-o", "IdentitiesOnly=yes", "-o", "PubkeyAuthentication=yes",
        "-o", "PreferredAuthentications=publickey,keyboard-interactive,password",
    ]
    private static let passwordOptions = [
        "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=keyboard-interactive,password",
        "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes",
    ]
    private static let authentications: [(SSHAuthentication, [String])] = [
        (.agent, []),
        (.key, ["-o", "IdentityFile=\(key)"] + keyOptions),
        (.password, passwordOptions),
        (.askEachTime, passwordOptions),
    ]
    /// Bad as a host, a user and a jump host.
    private static let hostile = [
        "", "-", "-oProxyCommand=touch x", "-lroot", "a b", " a", "a\tb", "%h", "a%%b", "a'b", "a\"b", "a\nb", "a\r\nb",
        "a\n", "a\0b", "a\u{7F}b", "a\u{85}b", "a\u{A0}b", "ProxyCommand=touch", "a;b", "a|b", "a&b", "a<b", "a>b",
        "$(touch x)", "`touch x`", "${HOME}", "{a}", "a\\", "-\u{301}a",
    ]

    static func paths(_ directory: String = "/run/cfm") throws -> SSHRuntimePaths {
        let id = try #require(UUID(uuidString: "0F8B2C4D-1E3A-4B5C-8D6E-7F9012345678"))
        return try SSHRuntimePaths(runtimeDirectory: directory, connection: id)
    }

    static func invocation(_ spec: ConnectionSpec, directory: String = "/run/cfm", home: String = home) throws
        -> SSHInvocation
    {
        try SSHInvocation(spec: spec, paths: paths(directory), homeDirectory: home)
    }

    /// The whole master command line; `options` is what the connection adds to the forced ones.
    static func master(_ options: [String], host: String, channel: SSHMasterChannel = .sftp) -> [String] {
        let start = [
            "/usr/bin/ssh", "-M", "-T", "-S", control, "-F", config, "-o", "RemoteCommand=none", "-o", "StdinNull=no",
        ]
        switch channel {
        case .sftp: return start + options + ["-s", "--", host, "sftp"]
        case .cat: return start + options + ["-o", "SessionType=default", "--", host, "cat"]
        }
    }

    // MARK: Templates

    @Test(arguments: authentications)
    func argumentListsEqualTheTemplates(authentication: SSHAuthentication, options: [String]) throws {
        let ssh = try Self.invocation(
            .ssh(
                host: "files.example.com", port: 2222, user: "anna", jumpHost: "ops@jump.example.com:2200",
                authentication: authentication, keyPath: Self.key, agentSocketPath: "/Users/anna/agent.sock"))
        let master =
            [
                "/usr/bin/ssh", "-M", "-T", "-S", Self.control, "-F", Self.config, "-o", "RemoteCommand=none",
                "-o", "StdinNull=no", "-p", "2222", "-l", "anna", "-J", "ops@jump.example.com:2200",
                "-o", "IdentityAgent=/Users/anna/agent.sock",
            ] + options
        #expect(ssh.controlMaster(.sftp) == master + ["-s", "--", "files.example.com", "sftp"])
        #expect(ssh.controlMaster(.cat) == master + ["-o", "SessionType=default", "--", "files.example.com", "cat"])
        for channel in SSHMasterChannel.allCases {
            #expect(ssh.resolve(channel) == ["/usr/bin/ssh", "-G"] + ssh.controlMaster(channel).dropFirst())
        }
        #expect(
            ssh.controlMaster(.sftp, behindProxy: true)
                == master[..<11] + ["-o", "ConnectTimeout=86400"] + master[11...]
                + ["-s", "--", "files.example.com", "sftp"])
        #expect(
            try ssh.subsystem("sftp") == [
                "/usr/bin/ssh", "-T", "-S", Self.control, "-F", Self.config, "-o", "ControlMaster=no",
                "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "ProxyCommand=/usr/bin/false",
                "-s", "--", "files.example.com", "sftp",
            ])
        #expect(
            try ssh.exec("ls -la '/a b'") == [
                "/usr/bin/ssh", "-T", "-S", Self.control, "-F", Self.config, "-o", "ControlMaster=no",
                "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "ProxyCommand=/usr/bin/false",
                "-o", "SessionType=default", "--", "files.example.com", "ls -la '/a b'",
            ])
        #expect(
            ssh.terminal() == [
                "/usr/bin/ssh", "-tt", "-F", Self.config, "-o", "ControlPath=\(Self.control)", "-o", "ControlMaster=no",
                "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ForwardAgent=no", "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "SessionType=default",
                "-p", "2222", "-l", "anna", "--", "files.example.com",
            ])
    }

    @Test(arguments: authentications)
    func unsetValuesAreLeftOut(authentication: SSHAuthentication, options: [String]) throws {
        let ssh = try Self.invocation(.ssh(host: "work", authentication: authentication, keyPath: Self.key))
        for channel in SSHMasterChannel.allCases {
            #expect(ssh.controlMaster(channel) == Self.master(options, host: "work", channel: channel))
        }
        #expect(
            ssh.terminal() == [
                "/usr/bin/ssh", "-tt", "-F", Self.config, "-o", "ControlPath=\(Self.control)", "-o", "ControlMaster=no",
                "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ForwardAgent=no", "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "SessionType=default",
                "--", "work",
            ])
    }

    @Test(arguments: ["check", "exit"])
    func controlCommandsNameOnlyTheSocket(command: String) {
        // No configuration file of the user, and a dummy host: the path has no token that needs one.
        #expect(
            SSHInvocation.control(command, controlPath: Self.control) == [
                "/usr/bin/ssh", "-F", "/dev/null", "-S", Self.control, "-O", command, "--", "x",
            ])
    }

    @Test func scpUsesTheSameArguments() throws {
        let lists = try [ConnectionProtocol.sftp, .scp].map { proto in
            let ssh = try Self.invocation(
                .ssh(
                    proto, host: "h", port: 2222, user: "anna", jumpHost: "jump", authentication: .key,
                    keyPath: Self.key, agentSocketPath: "/a", useUserConfig: false))
            return [
                ssh.controlMaster(.sftp), ssh.controlMaster(.cat), try ssh.exec("true"), ssh.terminal(),
                [try ssh.configFile(knownHostsFile: Self.knownHosts).contents],
            ]
        }
        #expect(lists[0] == lists[1])
    }

    // MARK: Specifications without a usable ssh configuration

    @Test(arguments: ConnectionProtocol.allCases.filter { $0 != .sftp && $0 != .scp })
    func otherProtocolsAreRejected(proto: ConnectionProtocol) {
        let spec = ConnectionSpec(protocol: proto, host: "h")
        #expect(throws: VFSError.nameInvalid("options")) { try Self.invocation(spec) }
    }

    @Test(arguments: [ConnectionProtocol.sftp, .scp])
    func keyWithoutAPathIsRejected(proto: ConnectionProtocol) {
        #expect(throws: VFSError.nameInvalid("privateKeyPath")) {
            try Self.invocation(.ssh(proto, host: "h", authentication: .key))
        }
    }

    // MARK: Hostile values

    @Test(arguments: hostile)
    func hostileNamesAreRejected(value: String) throws {
        #expect(throws: VFSError.nameInvalid("host")) { try Self.invocation(.ssh(host: value)) }
        #expect(throws: VFSError.nameInvalid("user")) { try Self.invocation(.ssh(host: "h", user: value)) }
        // An empty jump host means none.
        for jump in [value, "\(value)@jump"] where !jump.isEmpty {
            #expect(throws: VFSError.nameInvalid("jumpHost")) { try Self.invocation(.ssh(host: "h", jumpHost: jump)) }
        }
    }

    @Test(arguments: ["fe80::1%en0", "::1\0", "[::1]", "1:2", "host:22", "anna@host", "a/b", "ssh://h", "h\u{E4}st"])
    func otherHostsAreRejected(host: String) {
        #expect(throws: VFSError.nameInvalid("host")) { try Self.invocation(.ssh(host: host)) }
    }

    @Test(arguments: [
        "h", "example.com", "my_alias-1", "my_host-1.example.com", "192.0.2.7", "::1", "2001:db8::7",
        "::ffff:192.0.2.7",
    ])
    func ordinaryHostsGiveTheExactArguments(host: String) throws {
        #expect(try Self.invocation(.ssh(host: host)).controlMaster(.sftp) == Self.master([], host: host))
    }

    @Test(arguments: [1, 65535])
    func portLimitsAreAccepted(port: UInt16) throws {
        #expect(
            try Self.invocation(.ssh(host: "h", port: port)).controlMaster(.sftp)
                == Self.master(["-p", String(port)], host: "h"))
    }

    @Test(arguments: ["anna", "DOMAIN\\anna", "anna@example.com", "\u{E5}sa", "a-b_c.d+e"])
    func ordinaryUsersAreOneElement(user: String) throws {
        let master = try Self.invocation(.ssh(host: "h", user: user)).controlMaster(.sftp)
        #expect(master.suffix(6) == ["-l", user, "-s", "--", "h", "sftp"])
    }

    @Test(arguments: [
        "a,b", "none", "NONE", "jump:", "jump:0", "jump:65536", "jump:-1", "jump:+22", "jump:x", "jump:22:23", "::1",
        "[::1", "[::1]22", "[::1]:", "[jump]", "[fe80::1%en0]", "@jump", "a@", "DOMAIN\\a@jump", "a=b@jump",
        "\u{E5}@jump",
        "a:b@jump", "ssh://jump",
    ])
    func otherJumpHostsAreRejected(jump: String) {
        #expect(throws: VFSError.nameInvalid("jumpHost")) { try Self.invocation(.ssh(host: "h", jumpHost: jump)) }
    }

    @Test(arguments: [
        "jump", "jump:22", "a@jump", "me@jump:2222", "a@corp.example@jump:22", "[::1]", "a@[2001:db8::7]:2200",
    ])
    func ordinaryJumpHostsGiveTheExactArguments(jump: String) throws {
        #expect(
            try Self.invocation(.ssh(host: "h", jumpHost: jump)).controlMaster(.sftp)
                == Self.master(["-J", jump], host: "h"))
    }

    @Test(arguments: [
        "", "-i", "-oProxyCommand=x", "id", "~", "~root/id", "ProxyCommand=x", "%h", "/a\nProxyCommand x", "/a\r\nb",
        "/a\0b", "/a\u{7F}", "/${HOME}/id", "~/a\nb", "/${\u{301}HOME}",
    ])
    func hostilePathsAreRejected(path: String) {
        #expect(throws: VFSError.nameInvalid("privateKeyPath")) {
            try Self.invocation(.ssh(host: "h", authentication: .key, keyPath: path))
        }
        // An empty agent path means none.
        if path.isEmpty { return }
        #expect(throws: VFSError.nameInvalid("agentSocketPath")) {
            try Self.invocation(.ssh(host: "h", agentSocketPath: path))
        }
    }

    @Test(arguments: [
        ("/k/-id", "/k/-id"), ("~/.ssh/id", "/Users/anna/.ssh/id"), ("/k/%h", "/k/%%h"), ("/k/a b", "\"/k/a b\""),
        ("/k/a'b", "\"/k/a'b\""), ("/k/a\"b", "\"/k/a\\\"b\""), ("/k/a\\b", "\"/k/a\\\\b\""),
        ("/k/ProxyCommand=x", "\"/k/ProxyCommand=x\""), ("/k/$HOME #1", "\"/k/$HOME #1\""),
        // A combining mark must not hide the character before it.
        ("~/\u{301}id", "\"/Users/anna/\u{301}id\""),
        ("/k/\"\u{301}\\\u{301}%\u{301}", "\"/k/\\\"\u{301}\\\\\u{301}%%\u{301}\""),
    ])
    func ordinaryPathsAreTheValueOfAnOption(path: String, value: String) throws {
        let ssh = try Self.invocation(
            .ssh(host: "h", authentication: .key, keyPath: path, agentSocketPath: path))
        #expect(
            ssh.controlMaster(.sftp)
                == Self.master(
                    ["-o", "IdentityAgent=\(value)", "-o", "IdentityFile=\(value)"] + Self.keyOptions, host: "h"))
    }

    @Test(arguments: ["", "-", "-oProxyCommand=touch x", "--", "ls\0", "-\u{301}x"])
    func hostileCommandsAreRejected(command: String) throws {
        let ssh = try Self.invocation(.ssh(host: "h"))
        #expect(throws: VFSError.nameInvalid("command")) { try ssh.exec(command) }
    }

    @Test(arguments: [
        "ls -- '-rf'", "ls '/a b'", "ls %h", "ls \"a\"", "ls 'a\nb'", "ProxyCommand=touch x", "$(touch x)", " -x",
    ])
    func otherCommandsAreOneElement(command: String) throws {
        #expect(try Self.invocation(.ssh(host: "h")).exec(command).suffix(3) == ["--", "h", command])
    }

    /// `ssh` sends the one argument after the host as it is, so a path that is not UTF-8 reaches the server.
    @Test func aCommandThatIsNotUTF8IsOneElementOfItsBytes() throws {
        let command: [UInt8] = Array("ls -- '/a".utf8) + [0xFF, 0xC3, 0x28] + Array("'".utf8)
        let arguments = try Self.invocation(.ssh(host: "h")).exec(command)
        #expect(arguments.suffix(3) == [Array("--".utf8), Array("h".utf8), command])
        #expect(
            arguments.dropLast().map { String(decoding: $0, as: UTF8.self) }
                == (try Self.invocation(.ssh(host: "h")).exec("true").dropLast()))
        #expect(throws: VFSError.nameInvalid("command")) { try Self.invocation(.ssh(host: "h")).exec([0x2D, 0xFF]) }
        #expect(throws: VFSError.nameInvalid("command")) { try Self.invocation(.ssh(host: "h")).exec([0xFF, 0, 0x61]) }
    }

    @Test(arguments: ["", "-s", "a b", "sftp\n", "a%h", "a'b", "ProxyCommand=x", "a/b"])
    func hostileSubsystemsAreRejected(name: String) throws {
        let ssh = try Self.invocation(.ssh(host: "h"))
        #expect(throws: VFSError.nameInvalid("subsystem")) { try ssh.subsystem(name) }
    }

    @Test(arguments: ["", "Users/anna", "~", "-x", "/Users/a\nProxyCommand x", "/Users/a\0", "/${HOME}"])
    func hostileFilePathsAreRejected(path: String) throws {
        #expect(throws: VFSError.nameInvalid("homeDirectory")) { try Self.invocation(.ssh(host: "h"), home: path) }
        let ssh = try Self.invocation(.ssh(host: "h"))
        #expect(throws: VFSError.nameInvalid("knownHostsFile")) { try ssh.configFile(knownHostsFile: path) }
        #expect(throws: VFSError.nameInvalid("scratchKnownHostsFile")) {
            try ssh.configFile(knownHostsFile: Self.knownHosts, scratchKnownHostsFile: path)
        }
    }

    // MARK: Runtime paths

    @Test func runtimeFileNamesAreShort() throws {
        let paths = try Self.paths()
        #expect(paths.controlPath == Self.control)
        #expect(paths.configFile == Self.config)
        #expect(paths.scratchKnownHostsFile == "/run/cfm/k0f8b2c4d1e3a4b5")
        for path in [paths.controlPath, paths.configFile, paths.scratchKnownHostsFile] {
            #expect(try #require(path.split(separator: "/").last).utf8.count <= 16)
        }
        // SSHStaleMasters takes a name with this letter for a control socket.
        for path in [paths.configFile, paths.scratchKnownHostsFile] {
            let name = try #require(path.split(separator: "/").last)
            #expect(!name.hasPrefix(SSHRuntimePaths.controlPrefix))
        }
    }

    @Test func controlPathIsAtMost86Bytes() throws {
        let longest = "/" + String(repeating: "a", count: 68)
        #expect(try Self.paths(longest).controlPath.utf8.count == 86)
        #expect(throws: VFSError.nameInvalid("\(longest)a/c0f8b2c4d1e3a4b5")) { try Self.paths(longest + "a") }
    }

    @Test(arguments: ["", "run", "-x", "/a b", "/a%h", "/a'b", "/a\nb", "/a;b", "/$HOME", "/\u{E5}"])
    func hostileRuntimeDirectoriesAreRejected(directory: String) {
        #expect(throws: VFSError.nameInvalid(directory)) { try Self.paths(directory) }
    }

    // MARK: Environment

    private static func environment(
        home: String = "/Users/anna", user: String = "anna", agent: String? = "/run/agent",
        askpass: String = "/App/cfm-askpass", socket: String = "/run/cfm/a1", token: String = "c0ffee"
    ) throws -> [String: String] {
        try SSHEnvironment(
            homeDirectory: home, userName: user, authSocket: agent, askpassPath: askpass, askpassSocket: socket,
            askpassToken: token
        ).variables
    }

    @Test func environmentIsExactlyTheDocumentedOne() throws {
        var expected = [
            "HOME": "/Users/anna", "USER": "anna", "LOGNAME": "anna", "PATH": "/usr/bin:/bin", "LC_ALL": "C",
            "SSH_AUTH_SOCK": "/run/agent", "SSH_ASKPASS": "/App/cfm-askpass", "SSH_ASKPASS_REQUIRE": "force",
            "CFM_ASKPASS_SOCKET": "/run/cfm/a1", "CFM_ASKPASS_TOKEN": "c0ffee",
        ]
        #expect(try Self.environment() == expected)
        expected["SSH_AUTH_SOCK"] = nil
        #expect(try Self.environment(agent: nil) == expected)
        // To ssh an empty value means no agent.
        #expect(try Self.environment(agent: "") == expected)
    }

    @Test(arguments: ["", "relative", "/a\0b"])
    func environmentPathsMustBeAbsolute(bad: String) {
        #expect(throws: VFSError.nameInvalid(bad)) { try Self.environment(home: bad) }
        if !bad.isEmpty {
            #expect(throws: VFSError.nameInvalid(bad)) { try Self.environment(agent: bad) }
        }
        #expect(throws: VFSError.nameInvalid(bad)) { try Self.environment(askpass: bad) }
        #expect(throws: VFSError.nameInvalid(bad)) { try Self.environment(socket: bad) }
    }

    @Test func environmentRejectsNULWithoutRevealingTheToken() {
        #expect(throws: VFSError.nameInvalid("a\0")) { try Self.environment(user: "a\0") }
        #expect(throws: VFSError.nameInvalid("CFM_ASKPASS_TOKEN")) { try Self.environment(token: "secret\0") }
    }

    // MARK: Generated file

    #if os(macOS)
        private static let forcedOnMacOSOnly = "NoHostAuthenticationForProxyCommand no\n"
    #else
        private static let forcedOnMacOSOnly = ""
    #endif

    @Test func theKeepAliveIntervalIsThatOfTheCaller() throws {
        let ssh = try Self.invocation(.ssh(host: "h"))
        let lines = try ssh.configFile(knownHostsFile: Self.knownHosts, keepAliveInterval: .seconds(7)).contents
            .split(separator: "\n")
        #expect(lines.filter { $0.hasPrefix("ServerAliveInterval") } == ["ServerAliveInterval 7"])
    }

    static let forcedLines =
        """
        ControlMaster no
        ControlPath none
        ControlPersist no
        BatchMode no
        ClearAllForwardings yes
        PermitLocalCommand no
        ForkAfterAuthentication no
        LogLevel INFO
        ConnectTimeout 20
        NumberOfPasswordPrompts 3
        ServerAliveInterval 30
        ServerAliveCountMax 3
        UserKnownHostsFile "\(knownHosts)" /Users/anna/.ssh/known_hosts
        StrictHostKeyChecking ask
        FingerprintHash sha256
        UpdateHostKeys no
        HashKnownHosts no
        ForwardAgent no
        ForwardX11 no
        GlobalKnownHostsFile /etc/ssh/ssh_known_hosts
        KnownHostsCommand none
        VerifyHostKeyDNS no
        NoHostAuthenticationForLocalhost no
        CheckHostIP no

        """ + forcedOnMacOSOnly

    @Test func generatedFileHoldsTheForcedOptionsFirst() throws {
        let file = try Self.invocation(.ssh(host: "h")).configFile(knownHostsFile: Self.knownHosts)
        #expect(
            file.contents == Self.forcedLines + "Include /Users/anna/.ssh/config\nInclude /etc/ssh/ssh_config\n")
        #expect(!file.contents.contains("~"))
    }

    @Test func scratchFileComesBeforeTheOtherKnownHostsFiles() throws {
        let ssh = try Self.invocation(.ssh(host: "h"))
        let file = try ssh.configFile(
            knownHostsFile: Self.knownHosts, scratchKnownHostsFile: "/run/a b:\u{FC}/scratch")
        let lines = file.contents.split(separator: "\n")
        #expect(
            lines.filter { $0.hasPrefix("UserKnownHostsFile ") } == [
                "UserKnownHostsFile \"/run/a b:\u{FC}/scratch\" \"\(Self.knownHosts)\" /Users/anna/.ssh/known_hosts"
            ])
    }

    /// An option of this family makes ssh trust a key without a question, so a new one must not go unnoticed.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")))
    func everyOptionThatSkipsHostAuthenticationIsForced() throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/ssh")
        process.arguments = ["-F", "/dev/null", "-G", "host.invalid"]
        process.environment = ["HOME": "/nonexistent", "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let known = text.split(separator: "\n").map { String($0.prefix { $0 != " " }) }
            .filter { $0.hasPrefix("nohostauthentication") }
        let contents = try Self.invocation(.ssh(host: "h")).configFile(knownHostsFile: Self.knownHosts).contents
        let forced = contents.split(separator: "\n").map { $0.prefix { $0 != " " }.lowercased() }
        #expect(!known.isEmpty)
        #expect(Set(known).subtracting(forced) == [])
    }

    @Test func turningTheUserConfigOffDropsOnlyItsInclude() throws {
        let ssh = try Self.invocation(.ssh(host: "h", useUserConfig: false))
        let file = try ssh.configFile(knownHostsFile: Self.knownHosts)
        #expect(file.contents == Self.forcedLines + "Include /etc/ssh/ssh_config\n")
        #expect(!file.contents.contains("~"))
    }

    @Test func writtenFileIsPrivateAndReplacesWhatWasThere() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: UUID().uuidString).path(percentEncoded: false)
        try manager.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(atPath: directory) }
        let file = try Self.invocation(.ssh(host: "h")).configFile(knownHostsFile: Self.knownHosts)
        let mode = { (path: String) in try manager.attributesOfItem(atPath: path)[.posixPermissions] as? Int }

        try file.write(to: "\(directory)/new")
        #expect(try mode("\(directory)/new") == 0o600)

        #expect(
            manager.createFile(
                atPath: "\(directory)/old", contents: Data("old".utf8), attributes: [.posixPermissions: 0o644]))
        try file.write(to: "\(directory)/old")
        #expect(try mode("\(directory)/old") == 0o600)
        #expect(try String(contentsOfFile: "\(directory)/old", encoding: .utf8) == file.contents)

        // A symbolic link in the way is replaced, not followed.
        #expect(manager.createFile(atPath: "\(directory)/victim", contents: Data("keep".utf8)))
        try manager.createSymbolicLink(atPath: "\(directory)/link", withDestinationPath: "\(directory)/victim")
        try file.write(to: "\(directory)/link")
        #expect(try String(contentsOfFile: "\(directory)/victim", encoding: .utf8) == "keep")
        #expect(try mode("\(directory)/link") == 0o600)

        #expect(try manager.contentsOfDirectory(atPath: directory).sorted() == ["link", "new", "old", "victim"])
        #expect(throws: VFSError.self) { try file.write(to: "\(directory)/missing/file") }
    }

    // MARK: What the system ssh makes of it

    #if os(macOS)
        /// An option as the generated file forces it and as a user's config contradicts it, both as `ssh -G` prints them.
        private typealias Conflict = (
            option: String, userValue: String, printedUserValue: String, printedForcedValue: String?
        )

        private static func conflicts(_ probe: SSHGProbe) -> [Conflict] {
            let socket = "\(probe.root)/user.ctl"
            let hosts = "\(probe.root)/user_known_hosts"
            return [
                ("ControlMaster", "yes", "true", "false"),
                // ssh -G prints no controlpath line for "none".
                ("ControlPath", socket, socket, nil),
                ("ControlPersist", "10m", "600", "no"),
                ("BatchMode", "yes", "yes", "no"),
                ("ClearAllForwardings", "no", "no", "yes"),
                ("PermitLocalCommand", "yes", "yes", "no"),
                ("ForkAfterAuthentication", "yes", "yes", "no"),
                ("LogLevel", "QUIET", "QUIET", "INFO"),
                ("ConnectTimeout", "99", "99", "20"),
                ("NumberOfPasswordPrompts", "1", "1", "3"),
                ("ServerAliveInterval", "98", "98", "30"),
                ("ServerAliveCountMax", "97", "97", "3"),
                (
                    "UserKnownHostsFile", hosts, hosts, "\(probe.root)/App Data/known %h \(probe.home)/.ssh/known_hosts"
                ),
                ("StrictHostKeyChecking", "no", "false", "ask"),
                ("FingerprintHash", "md5", "MD5", "SHA256"),
                ("UpdateHostKeys", "yes", "true", "false"),
                ("HashKnownHosts", "yes", "yes", "no"),
                ("ForwardAgent", "yes", "yes", "no"),
                ("ForwardX11", "yes", "yes", "no"),
                (
                    "GlobalKnownHostsFile", "\(probe.root)/global_known_hosts", "\(probe.root)/global_known_hosts",
                    "/etc/ssh/ssh_known_hosts"
                ),
                // ssh -G prints no knownhostscommand line for "none".
                ("KnownHostsCommand", "/usr/bin/true", "/usr/bin/true", nil),
                ("VerifyHostKeyDNS", "yes", "true", "false"),
                ("NoHostAuthenticationForLocalhost", "yes", "yes", "no"),
                ("CheckHostIP", "yes", "yes", "no"),
                ("NoHostAuthenticationForProxyCommand", "yes", "yes", "no"),
            ]
        }

        /// Writes the generated file to its place in the probe's directory.
        static func prepare(_ probe: SSHGProbe, _ spec: ConnectionSpec, knownHosts: String? = nil) throws
            -> SSHInvocation
        {
            let ssh = try invocation(spec, directory: probe.root, home: probe.home)
            try ssh.configFile(knownHostsFile: knownHosts ?? "\(probe.root)/App Data/known %h")
                .write(to: paths(probe.root).configFile)
            return ssh
        }

        @Test func forcedOptionsWinOverTheUserConfig() throws {
            try SSHGProbe.run { probe in
                let conflicts = Self.conflicts(probe)
                try probe.writeUserConfig(
                    "Host *\n" + conflicts.map { "\($0.option) \($0.userValue)\n" }.joined() + "User from-config\n")
                let ssh = try Self.prepare(
                    probe, .ssh(host: "files.example.com", jumpHost: "ops@jump.example.com:2200"))
                let path = try Self.paths(probe.root).configFile
                let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
                let forced = lines.filter { !$0.hasPrefix("Include ") }
                #expect(forced.map { $0.prefix { $0 != " " } } == conflicts.map { $0.option[...] })
                #expect(lines.contains("ControlPath none"))

                // The options as the file alone gives them, for the target and for the jump host, then the real master.
                let target = try probe.read(
                    ["/usr/bin/ssh", "-F", path, "--", "files.example.com"], withLogLevel: true)
                let jump = try probe.read(
                    ["/usr/bin/ssh", "-F", path, "-l", "ops", "-p", "2200", "--", "jump.example.com"],
                    withLogLevel: true)
                for result in [target, jump] {
                    for conflict in conflicts {
                        #expect(
                            result.options[conflict.option.lowercased()] == conflict.printedForcedValue.map { [$0] },
                            "\(conflict.option)")
                    }
                }
                #expect(target.options["user"] == ["from-config"])
                #expect(jump.options["user"] == ["ops"])
                #expect(jump.options["port"] == ["2200"])
                for channel in SSHMasterChannel.allCases {
                    let master = try probe.read(ssh.controlMaster(channel), withLogLevel: true)
                    #expect(master.options["proxyjump"] == ["ops@jump.example.com:2200"])
                    // `-M` wins over the file's `ControlMaster no`, and `-S` over its `ControlPath none`.
                    #expect(master.options["controlmaster"] == ["true"])
                    #expect(master.options["controlpath"] == [try Self.paths(probe.root).controlPath])
                    for conflict in conflicts where !["ControlMaster", "ControlPath"].contains(conflict.option) {
                        #expect(
                            master.options[conflict.option.lowercased()] == conflict.printedForcedValue.map { [$0] },
                            "\(conflict.option)")
                    }
                }

                // Without the forced part every conflicting value applies, so the check above proves something.
                // The command is there because ssh refuses ForkAfterAuthentication without one.
                let control = "\(probe.root)/control"
                try lines.filter { $0.hasPrefix("Include ") }.joined(separator: "\n")
                    .write(toFile: control, atomically: true, encoding: .utf8)
                let unforced = try probe.read(
                    ["/usr/bin/ssh", "-F", control, "--", "files.example.com", "true"], withLogLevel: true)
                for conflict in conflicts {
                    #expect(
                        unforced.options[conflict.option.lowercased()] == [conflict.printedUserValue],
                        "\(conflict.option)")
                }
            }
        }

        @Test func sshReadsTheThreeKnownHostsFilesInOrder() throws {
            try SSHGProbe.run { probe in
                let ssh = try Self.invocation(.ssh(host: "h"), directory: probe.root, home: probe.home)
                let scratch = "\(probe.root)/scratch a:\u{FC}"
                let app = "\(probe.root)/App Data:\u{FC}/known hosts"
                let path = try Self.paths(probe.root).configFile
                try ssh.configFile(knownHostsFile: app, scratchKnownHostsFile: scratch).write(to: path)
                let options = try probe.read(["/usr/bin/ssh", "-F", path, "--", "h"]).options
                #expect(options["userknownhostsfile"] == ["\(scratch) \(app) \(probe.home)/.ssh/known_hosts"])
            }
        }

        @Test func masterAndChannelsKeepTheirPipesWhateverTheUserConfigSays() throws {
            try SSHGProbe.run { probe in
                try probe.writeUserConfig(
                    "RemoteCommand tmux\nRequestTTY force\nStdinNull yes\nSessionType none\n")
                let ssh = try Self.prepare(probe, .ssh(host: "h"))
                let sessions = [
                    (ssh.controlMaster(.sftp), "subsystem"), (ssh.controlMaster(.cat), "default"),
                    (try ssh.subsystem("sftp"), "subsystem"), (try ssh.exec("true"), "default"),
                ]
                for (arguments, type) in sessions {
                    let options = try probe.read(arguments).options
                    #expect(options["requesttty"] == ["false"])
                    #expect(options["stdinnull"] == ["no"])
                    #expect(options["sessiontype"] == [type])
                    #expect(options["remotecommand"] == nil)
                }
            }
        }

        @Test func keyOptionsWinOverTheUserConfig() throws {
            try SSHGProbe.run { probe in
                try probe.writeUserConfig("PubkeyAuthentication no\nPreferredAuthentications password\n")
                let ssh = try Self.prepare(probe, .ssh(host: "h", authentication: .key, keyPath: "\(probe.root)/id"))
                for channel in SSHMasterChannel.allCases {
                    let options = try probe.read(ssh.controlMaster(channel)).options
                    #expect(options["pubkeyauthentication"] == ["true"])
                    #expect(options["preferredauthentications"] == ["publickey,keyboard-interactive,password"])
                }
            }
        }

        @Test func passwordOptionsWinOverTheUserConfig() throws {
            try SSHGProbe.run { probe in
                try probe.writeUserConfig(
                    """
                    PubkeyAuthentication yes
                    PreferredAuthentications publickey
                    PasswordAuthentication no
                    KbdInteractiveAuthentication no

                    """)
                func values(_ authentication: SSHAuthentication) throws -> [[String]?] {
                    let ssh = try Self.prepare(probe, .ssh(host: "h", authentication: authentication))
                    let options = try probe.read(ssh.controlMaster(.sftp)).options
                    return [
                        options["pubkeyauthentication"], options["preferredauthentications"],
                        options["passwordauthentication"], options["kbdinteractiveauthentication"],
                    ]
                }
                let forced = [["false"], ["keyboard-interactive,password"], ["yes"], ["yes"]]
                #expect(try values(.password) == forced)
                #expect(try values(.askEachTime) == forced)
                // The agent choice adds no options, so the user's values apply.
                #expect(try values(.agent) == [["true"], ["publickey"], ["no"], ["no"]])
            }
        }

        @Test func terminalOptionsWinOverTheFileAndTheUserConfig() throws {
            try SSHGProbe.run { probe in
                try probe.writeUserConfig(
                    "ProxyCommand /usr/bin/true\nForwardAgent yes\nRemoteCommand tmux\nSessionType none\nStdinNull yes\n"
                )
                let ssh = try Self.prepare(probe, .ssh(host: "h"))
                let path = try Self.paths(probe.root).configFile
                let file = try probe.read(["/usr/bin/ssh", "-F", path, "--", "h"]).options
                #expect(file["batchmode"] == ["no"])
                #expect(file["stricthostkeychecking"] == ["ask"])
                #expect(file["proxycommand"] == ["/usr/bin/true"])

                let terminal = try probe.read(ssh.terminal()).options
                #expect(terminal["batchmode"] == ["yes"])
                #expect(terminal["stricthostkeychecking"] == ["true"])
                #expect(terminal["proxycommand"] == ["/usr/bin/false"])
                #expect(terminal["forwardagent"] == ["no"])
                // Else ssh refuses a command of ours, which starts the shell in the folder of the pane.
                #expect(terminal["remotecommand"] == nil || terminal["remotecommand"] == ["none"])
                #expect(terminal["sessiontype"] == ["default"])
                #expect(terminal["stdinnull"] == ["no"])
                #expect(terminal["controlmaster"] == ["false"])
                #expect(terminal["controlpath"] == [try Self.paths(probe.root).controlPath])
            }
        }

        @Test func sshReadsAnIdentityPathBackAsItWasMeant() throws {
            try SSHGProbe.run { probe in
                let path = "\(probe.root)/my \"k\"\\%h"
                let ssh = try Self.prepare(
                    probe, .ssh(host: "h", authentication: .key, keyPath: path, agentSocketPath: path))
                let options = try probe.read(ssh.controlMaster(.sftp)).options
                // ssh -G prints this one before it expands tokens, and the agent's path afterwards.
                #expect(options["identityfile"] == [path.replacing("%", with: "%%")])
                #expect(options["identityagent"] == [path])
                #expect(options["identitiesonly"] == ["yes"])
            }
        }

        @Test(arguments: ["home", "h [1]*?%h\"q\\z", "#a 'b' $HOME", "x*\u{301}%\u{301}\"\u{301}"])
        func userConfigIsReadFromAnyHomeDirectoryUnlessTurnedOff(homeName: String) throws {
            try SSHGProbe.run(homeName: homeName) { probe in
                try probe.writeUserConfig("Port 2201\n")
                let arguments = ["/usr/bin/ssh", "-F", try Self.paths(probe.root).configFile, "--", "h"]

                _ = try Self.prepare(probe, .ssh(host: "h"))
                let on = try probe.read(arguments)
                #expect(on.options["port"] == ["2201"])
                #expect(on.configurationFiles.contains("\(probe.home)/.ssh/config"))
                #expect(on.configurationFiles.contains("/etc/ssh/ssh_config"))

                _ = try Self.prepare(probe, .ssh(host: "h", useUserConfig: false))
                let off = try probe.read(arguments)
                #expect(off.options["port"] == ["22"])
                #expect(!off.configurationFiles.contains("\(probe.home)/.ssh/config"))
                #expect(off.configurationFiles.contains("/etc/ssh/ssh_config"))
            }
        }
    #endif
}
