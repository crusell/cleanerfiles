import Foundation
import SSHTransport
import TestSupport
import Testing
import VFS

/// Hostile values in every field. The outcome of each value is stated, so that neither a weaker nor a stricter
/// validator passes.
extension Unit_SSH_Arguments {
    private enum Hostile {
        /// Values that `ssh` accepts in a user name. They may appear only as the argument of `-l`.
        static let acceptedUsers = ["*", "[x]", ",", "\u{E9}"]
        static let otherValues = [
            "", "-", "-x", "-oProxyCommand=x", "ProxyCommand=x", "a b", "a\tb", "a\nb", "a\rb", "a\0b", "%h", "%%",
            "${HOME}", "$(x)", "`x`", "'", "\"", "a\\", ";", "#",
        ]
        static let all = otherValues + acceptedUsers
        static let rejectedCommands = ["", "-", "-x", "-oProxyCommand=x", "a\0b"]
        /// Values that no path may contain. All others are quoted.
        static let rejectedInPaths = ["a\tb", "a\nb", "a\rb", "a\0b", "${HOME}"]

        static let directory = "/run/cfm"
        static let home = "/Users/anna"
        static let knownHosts = "/k/known_hosts"
        static let keywords = [
            "ControlMaster", "ControlPath", "ControlPersist", "BatchMode", "ClearAllForwardings", "PermitLocalCommand",
            "ForkAfterAuthentication", "LogLevel", "ConnectTimeout", "ServerAliveInterval", "ServerAliveCountMax",
            "UserKnownHostsFile", "StrictHostKeyChecking", "FingerprintHash", "UpdateHostKeys", "HashKnownHosts",
            "ForwardAgent", "ForwardX11", "Include", "Include",
        ]

        static func paths(_ directory: String = directory) throws -> SSHRuntimePaths {
            let id = try #require(UUID(uuidString: "0F8B2C4D-1E3A-4B5C-8D6E-7F9012345678"))
            return try SSHRuntimePaths(runtimeDirectory: directory, connection: id)
        }

        static func invocation(_ spec: ConnectionSpec, directory: String = directory, home: String = home) throws
            -> SSHInvocation
        {
            try SSHInvocation(spec: spec, paths: paths(directory), homeDirectory: home)
        }

        static func expectRejected(_ spec: ConnectionSpec, _ field: String) {
            #expect(throws: VFSError.nameInvalid(field)) { try invocation(spec) }
        }

        /// The whole master command line for a target without authentication options.
        static func master(_ options: [String], host: String) throws -> [String] {
            let paths = try paths()
            return ["/usr/bin/ssh", "-M", "-N", "-S", paths.controlPath, "-F", paths.configFile] + options
                + ["--", host]
        }

        /// The path with the hostile value at the start of a component, inside one and as the whole last one.
        static func pathForms(_ value: String, below directory: String) -> [String] {
            ["\(directory)/\(value)b", "\(directory)/a\(value)b", "\(directory)/a\(value)/id"]
        }
    }

    /// An argument list taken apart with the option grammar of `ssh`.
    private struct CommandLine {
        var options: [String] = []
        var settings: [(key: String, value: String)] = []
        var operands: [String] = []

        init(_ arguments: [String]) throws {
            #expect(arguments.first == "/usr/bin/ssh")
            var rest = arguments.dropFirst()
            while let argument = rest.popFirst() {
                switch argument {
                case "-M", "-N", "-s", "-tt":
                    options.append(argument)
                case "-S", "-F", "-p", "-l", "-J":
                    let value = rest.popFirst()
                    options += [argument, try #require(value)]
                case "-o":
                    let next = rest.popFirst()
                    let setting = try #require(next)
                    let equals = try #require(setting.firstIndex(of: "="))
                    settings.append((String(setting[..<equals]), String(setting[setting.index(after: equals)...])))
                case "--":
                    operands = Array(rest)
                    // Not even here, although `--` stops ssh from reading options after the host.
                    for operand in operands { #expect(operand.utf8.first != UInt8(ascii: "-")) }
                    return
                default:
                    Issue.record("unexpected element \(argument)")
                    return
                }
            }
            Issue.record("no -- in \(arguments)")
        }

        func values(_ key: String) -> [String] {
            settings.filter { $0.key == key }.map(\.value)
        }
    }

    /// Reads a list of option values as `ssh` does: double quotes, backslash escapes, then `%%`. This is written
    /// independently of the code under test. Nil when a quote is open or a `%` token is left.
    private static func readBack(_ text: some StringProtocol) -> [String]? {
        var words: [[UInt8]] = []
        var word: [UInt8]?
        var quoted = false
        var bytes = Array(text.utf8)[...]
        while let byte = bytes.popFirst() {
            switch byte {
            case UInt8(ascii: "\""):
                quoted.toggle()
                word = word ?? []
            case UInt8(ascii: "\\"):
                guard let next = bytes.popFirst() else { return nil }
                word = (word ?? []) + [next]
            case UInt8(ascii: "%"):
                guard bytes.popFirst() == byte else { return nil }
                word = (word ?? []) + [byte]
            case UInt8(ascii: " ") where !quoted, UInt8(ascii: "\t") where !quoted:
                if let word { words.append(word) }
                word = nil
            case UInt8(ascii: "#") where !quoted && word == nil, UInt8(ascii: "'") where !quoted:
                return nil
            default:
                word = (word ?? []) + [byte]
            }
        }
        guard !quoted else { return nil }
        if let word { words.append(word) }
        return words.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: Host, port, user, jump host and command

    @Test(arguments: Hostile.all)
    func hostileHostsAndJumpHostsAreAllRejected(value: String) {
        Hostile.expectRejected(.ssh(host: value), "host")
        // An empty jump host means none.
        for jump in [value, "me@\(value)", "\(value)@jump", "\(value):22"] where !jump.isEmpty {
            Hostile.expectRejected(.ssh(host: "h", jumpHost: jump), "jumpHost")
        }
    }

    @Test func portZeroIsRejected() {
        Hostile.expectRejected(.ssh(host: "h", port: 0), "port")
    }

    @Test(arguments: [":0", ":65536", ":-1", ":22x", ": 22", ":"], ["jump", "me@jump", "[2001:db8::1]"])
    func hostileJumpPortsAreRejected(port: String, jump: String) {
        Hostile.expectRejected(.ssh(host: "h", jumpHost: jump + port), "jumpHost")
    }

    @Test(arguments: Hostile.otherValues)
    func hostileUsersAreRejected(user: String) {
        Hostile.expectRejected(.ssh(host: "h", user: user), "user")
    }

    @Test(arguments: Hostile.acceptedUsers + ["DOMAIN\\user", "user@domain", "first.last"])
    func acceptedUsersAreOnlyTheArgumentOfTheLoginOption(user: String) throws {
        let ssh = try Hostile.invocation(.ssh(host: "h", user: user))
        #expect(try ssh.controlMaster() == Hostile.master(["-l", user], host: "h"))
        #expect(ssh.terminal().suffix(4) == ["-l", user, "--", "h"])
        #expect(ssh.terminal().filter { $0.contains(user) }.count == 1)
        for channel in [try ssh.subsystem("sftp"), try ssh.exec("true")] {
            #expect(!channel.contains { $0.contains(user) })
        }
        #if os(macOS)
            try SSHGProbe.run { probe in
                let ssh = try Self.prepared(probe, .ssh(host: "h", user: user))
                #expect(try probe.read(ssh.controlMaster()).options["user"] == [user])
            }
        #endif
    }

    @Test(arguments: ["example.com", "my_alias-1", "192.0.2.1", "2001:db8::1"])
    func ordinaryHostsGiveTheExactArguments(host: String) throws {
        #expect(try Hostile.invocation(.ssh(host: host)).controlMaster() == Hostile.master([], host: host))
    }

    @Test(arguments: ["jump", "me@jump:2222", "me@[2001:db8::1]:2222"])
    func ordinaryJumpHostsGiveTheExactArguments(jump: String) throws {
        #expect(
            try Hostile.invocation(.ssh(host: "h", jumpHost: jump)).controlMaster()
                == Hostile.master(["-J", jump], host: "h"))
    }

    @Test(arguments: [1, 65535])
    func portLimitsGiveTheExactArguments(port: UInt16) throws {
        #expect(
            try Hostile.invocation(.ssh(host: "h", port: port)).controlMaster()
                == Hostile.master(["-p", String(port)], host: "h"))
    }

    @Test(arguments: Hostile.all)
    func hostileCommandsAreRejectedOrOneElement(command: String) throws {
        let ssh = try Hostile.invocation(.ssh(host: "h"))
        if Hostile.rejectedCommands.contains(command) {
            #expect(throws: VFSError.nameInvalid("command")) { try ssh.exec(command) }
            return
        }
        let arguments = try ssh.exec(command)
        #expect(try arguments == ssh.exec("true").dropLast() + [command])
        #expect(try CommandLine(arguments).operands == ["h", command])
    }

    // MARK: Paths

    @Test(arguments: Hostile.all)
    func pathsThatStartWithAHostileValueAreRejected(value: String) throws {
        for path in [value, "\(value)/k/id"] where !path.hasPrefix("/") {
            Hostile.expectRejected(.ssh(host: "h", authentication: .key, keyPath: path), "privateKeyPath")
            // An empty agent path means none.
            if !path.isEmpty { Hostile.expectRejected(.ssh(host: "h", agentSocketPath: path), "agentSocketPath") }
            let target = ConnectionSpec.ssh(host: "h")
            #expect(throws: VFSError.nameInvalid("homeDirectory")) { try Hostile.invocation(target, home: path) }
            let ssh = try Hostile.invocation(target)
            #expect(throws: VFSError.nameInvalid("knownHostsFile")) { try ssh.configFile(knownHostsFile: path) }
        }
    }

    @Test(arguments: Hostile.all)
    func hostileKeyAndAgentPathsAreOnlyTheValueOfTheirOption(value: String) throws {
        for (path, full) in zip(
            Hostile.pathForms(value, below: "/k") + Hostile.pathForms(value, below: "~"),
            Hostile.pathForms(value, below: "/k") + Hostile.pathForms(value, below: Hostile.home))
        {
            if Hostile.rejectedInPaths.contains(value) {
                Hostile.expectRejected(.ssh(host: "h", authentication: .key, keyPath: path), "privateKeyPath")
                Hostile.expectRejected(.ssh(host: "h", agentSocketPath: path), "agentSocketPath")
                continue
            }
            let target = { (path: String) in
                ConnectionSpec.ssh(host: "h", authentication: .key, keyPath: path, agentSocketPath: path)
            }
            let ssh = try Hostile.invocation(target(path))
            let line = try CommandLine(ssh.controlMaster())
            #expect(line.settings.map(\.key) == ["IdentityAgent", "IdentityFile", "IdentitiesOnly"])
            #expect(line.values("IdentityAgent").map(Self.readBack) == [[full]])
            #expect(line.values("IdentityFile").map(Self.readBack) == [[full]])
            #expect(line.operands == ["h"])

            // Nothing else depends on the path, and no element that begins with "-" does.
            let plain = try Hostile.invocation(target("/k/id"))
            let plainMaster = plain.controlMaster()
            #expect(ssh.controlMaster().count == plainMaster.count)
            #expect(ssh.controlMaster().filter { $0.hasPrefix("-") } == plainMaster.filter { $0.hasPrefix("-") })
            #expect(ssh.terminal() == plain.terminal())
            #expect(try ssh.exec("true") == plain.exec("true"))
            #expect(try ssh.subsystem("sftp") == plain.subsystem("sftp"))
        }
    }

    @Test(arguments: Hostile.all)
    func hostileFilePathsAddNoLineToTheGeneratedFile(value: String) throws {
        for path in Hostile.pathForms(value, below: "/k") {
            let target = ConnectionSpec.ssh(host: "h")
            let ordinary = try Hostile.invocation(target)
            if Hostile.rejectedInPaths.contains(value) {
                #expect(throws: VFSError.nameInvalid("homeDirectory")) { try Hostile.invocation(target, home: path) }
                #expect(throws: VFSError.nameInvalid("knownHostsFile")) {
                    try ordinary.configFile(knownHostsFile: path)
                }
                continue
            }
            let ssh = try Hostile.invocation(target, home: path)
            #expect(ssh.controlMaster() == ordinary.controlMaster())
            #expect(ssh.terminal() == ordinary.terminal())

            let contents = try ssh.configFile(knownHostsFile: path).contents
            #expect(contents.utf8.last == UInt8(ascii: "\n"))
            let lines = contents.utf8.dropLast().split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            #expect(lines.map { String($0.prefix { $0 != " " }) } == Hostile.keywords)
            let values = lines.map { $0.drop { $0 != " " }.dropFirst() }
            #expect(Self.readBack(values[11]) == [path, "\(path)/.ssh/known_hosts"])
            #expect(values[19] == "/etc/ssh/ssh_config")

            // Turning the user's config off leaves out its Include and nothing else.
            let off = try Hostile.invocation(.ssh(host: "h", useUserConfig: false), home: path)
            var remaining = lines
            remaining.remove(at: 18)
            #expect(
                try off.configFile(knownHostsFile: path).contents == remaining.map { "\($0)\n" }.joined())
        }
    }

    // MARK: What the system ssh makes of the accepted values

    #if os(macOS)
        private static let watched = ["proxycommand", "localcommand", "forwardagent", "stricthostkeychecking"]

        /// Writes a user config that sets some of the watched options, and the generated file.
        private static func prepared(_ probe: SSHGProbe, _ spec: ConnectionSpec, knownHosts: String? = nil) throws
            -> SSHInvocation
        {
            try probe.writeUserConfig(
                "Port 2201\nLocalCommand from-config\nForwardAgent yes\nStrictHostKeyChecking no\n")
            let ssh = try Hostile.invocation(spec, directory: probe.root, home: probe.home)
            try ssh.configFile(knownHostsFile: knownHosts ?? "\(probe.root)/known_hosts")
                .write(to: Hostile.paths(probe.root).configFile)
            return ssh
        }

        private static func expectWatchedOptions(_ result: SSHGProbe.Result, proxyCommand: [String]?) {
            let expected: [[String]?] = [proxyCommand, ["from-config"], ["no"], ["ask"]]
            #expect(watched.map { result.options[$0] } == expected)
            #expect(result.options["host"] == ["target.example.com"])
            #expect(result.options["hostname"] == ["target.example.com"])
            #expect(result.options["port"] == ["2201"])
        }

        @Test(arguments: Hostile.all.filter { !Hostile.rejectedInPaths.contains($0) })
        func acceptedPathsChangeNoOtherOption(value: String) throws {
            // The home directory's name begins with the value in one run and contains it in the other.
            for homeName in ["\(value)b", "a\(value)b"] {
                try SSHGProbe.run(homeName: homeName) { probe in
                    for path in Hostile.pathForms(value, below: probe.root) {
                        let target = ConnectionSpec.ssh(
                            host: "target.example.com", authentication: .key, keyPath: path, agentSocketPath: path)
                        let ssh = try Self.prepared(probe, target, knownHosts: path)
                        let result = try probe.read(ssh.controlMaster())
                        Self.expectWatchedOptions(result, proxyCommand: nil)
                        #expect(result.options["identityfile"] == [path.replacing("%", with: "%%")])
                        #expect(result.options["identityagent"] == [path])
                        #expect(result.options["userknownhostsfile"] == ["\(path) \(probe.home)/.ssh/known_hosts"])
                        #expect(result.configurationFiles.contains("\(probe.home)/.ssh/config"))
                    }
                }
            }
        }

        @Test(arguments: Hostile.all.filter { !Hostile.rejectedCommands.contains($0) })
        func acceptedCommandsLeaveTheHostAlone(command: String) throws {
            try SSHGProbe.run { probe in
                let ssh = try Self.prepared(probe, .ssh(host: "target.example.com"))
                for arguments in [try ssh.exec(command), try ssh.subsystem("sftp")] {
                    Self.expectWatchedOptions(try probe.read(arguments), proxyCommand: ["/usr/bin/false"])
                }
            }
        }
    #endif
}
