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

        static func expectRejected(_ spec: ConnectionSpec, _ field: String) {
            #expect(throws: VFSError.nameInvalid(field)) { try Unit_SSH_Arguments.invocation(spec) }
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
                case "-M", "-T", "-s", "-tt":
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
        let ssh = try Self.invocation(.ssh(host: "h", user: user))
        for channel in SSHMasterChannel.allCases {
            #expect(ssh.controlMaster(channel) == Self.master(["-l", user], host: "h", channel: channel))
        }
        #expect(ssh.terminal().suffix(4) == ["-l", user, "--", "h"])
        #expect(ssh.terminal().filter { $0.contains(user) }.count == 1)
        for channel in [try ssh.subsystem("sftp"), try ssh.exec("true")] {
            #expect(!channel.contains { $0.contains(user) })
        }
        #if os(macOS)
            try SSHGProbe.run { probe in
                let ssh = try Self.prepareWatched(probe, .ssh(host: "h", user: user))
                #expect(try probe.read(ssh.controlMaster(.sftp)).options["user"] == [user])
            }
        #endif
    }

    @Test(arguments: Hostile.all)
    func hostileCommandsAreRejectedOrOneElement(command: String) throws {
        let ssh = try Self.invocation(.ssh(host: "h"))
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
            #expect(throws: VFSError.nameInvalid("homeDirectory")) { try Self.invocation(target, home: path) }
            let ssh = try Self.invocation(target)
            #expect(throws: VFSError.nameInvalid("knownHostsFile")) { try ssh.configFile(knownHostsFile: path) }
            #expect(throws: VFSError.nameInvalid("scratchKnownHostsFile")) {
                try ssh.configFile(knownHostsFile: "/k/known_hosts", scratchKnownHostsFile: path)
            }
        }
    }

    @Test(arguments: Hostile.all)
    func hostileKeyAndAgentPathsAreOnlyTheValueOfTheirOption(value: String) throws {
        for (path, full) in zip(
            Hostile.pathForms(value, below: "/k") + Hostile.pathForms(value, below: "~"),
            Hostile.pathForms(value, below: "/k") + Hostile.pathForms(value, below: Self.home))
        {
            if Hostile.rejectedInPaths.contains(value) {
                Hostile.expectRejected(.ssh(host: "h", authentication: .key, keyPath: path), "privateKeyPath")
                Hostile.expectRejected(.ssh(host: "h", agentSocketPath: path), "agentSocketPath")
                continue
            }
            let target = { (path: String) in
                ConnectionSpec.ssh(host: "h", authentication: .key, keyPath: path, agentSocketPath: path)
            }
            let ssh = try Self.invocation(target(path))
            let plain = try Self.invocation(target("/k/id"))
            let settings = [
                "RemoteCommand", "StdinNull", "IdentityAgent", "IdentityFile", "IdentitiesOnly",
                "PubkeyAuthentication", "PreferredAuthentications",
            ]
            for channel in SSHMasterChannel.allCases {
                let line = try CommandLine(ssh.controlMaster(channel))
                #expect(line.settings.map(\.key) == settings + (channel == .cat ? ["SessionType"] : []))
                #expect(line.values("IdentityAgent").map(Self.readBack) == [[full]])
                #expect(line.values("IdentityFile").map(Self.readBack) == [[full]])
                #expect(line.operands == ["h", channel == .cat ? "cat" : "sftp"])

                // Nothing else depends on the path, and no element that begins with "-" does.
                let master = ssh.controlMaster(channel)
                let plainMaster = plain.controlMaster(channel)
                #expect(master.count == plainMaster.count)
                #expect(master.filter { $0.hasPrefix("-") } == plainMaster.filter { $0.hasPrefix("-") })
            }
            #expect(ssh.terminal() == plain.terminal())
            #expect(try ssh.exec("true") == plain.exec("true"))
            #expect(try ssh.subsystem("sftp") == plain.subsystem("sftp"))
        }
    }

    @Test(arguments: Hostile.all)
    func hostileFilePathsAddNoLineToTheGeneratedFile(value: String) throws {
        for path in Hostile.pathForms(value, below: "/k") {
            let target = ConnectionSpec.ssh(host: "h")
            let ordinary = try Self.invocation(target)
            if Hostile.rejectedInPaths.contains(value) {
                #expect(throws: VFSError.nameInvalid("homeDirectory")) { try Self.invocation(target, home: path) }
                #expect(throws: VFSError.nameInvalid("knownHostsFile")) {
                    try ordinary.configFile(knownHostsFile: path)
                }
                #expect(throws: VFSError.nameInvalid("scratchKnownHostsFile")) {
                    try ordinary.configFile(knownHostsFile: "/k/known_hosts", scratchKnownHostsFile: path)
                }
                continue
            }
            let ssh = try Self.invocation(target, home: path)
            #expect(ssh.controlMaster(.sftp) == ordinary.controlMaster(.sftp))
            #expect(ssh.terminal() == ordinary.terminal())

            let contents = try ssh.configFile(knownHostsFile: path).contents
            #expect(contents.utf8.last == UInt8(ascii: "\n"))
            let lines = contents.utf8.dropLast().split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            let forcedKeywords = Self.forcedLines.split(separator: "\n").map { $0.prefix { $0 != " " } }
            #expect(lines.map { $0.prefix { $0 != " " } } == forcedKeywords + ["Include", "Include"])
            let knownHosts = try #require(lines.first { $0.hasPrefix("UserKnownHostsFile ") })
            #expect(Self.readBack(knownHosts.drop { $0 != " " }) == [path, "\(path)/.ssh/known_hosts"])
            #expect(lines.last == "Include /etc/ssh/ssh_config")

            // The scratch file is one more path on that line, and nothing else changes.
            let scratched = try ssh.configFile(knownHostsFile: path, scratchKnownHostsFile: "\(path).scratch").contents
            let changed = scratched.utf8.split(separator: UInt8(ascii: "\n")).map {
                String(decoding: $0, as: UTF8.self)
            }
            #expect(changed.count == lines.count)
            #expect(changed.filter { !$0.hasPrefix("UserKnownHostsFile ") } == lines.filter { $0 != knownHosts })
            let three = try #require(changed.first { $0.hasPrefix("UserKnownHostsFile ") })
            #expect(
                Self.readBack(three.drop { $0 != " " }) == ["\(path).scratch", path, "\(path)/.ssh/known_hosts"])

            // Turning the user's config off leaves out its Include and nothing else.
            let off = try Self.invocation(.ssh(host: "h", useUserConfig: false), home: path)
            var remaining = lines
            remaining.remove(at: lines.count - 2)
            #expect(
                try off.configFile(knownHostsFile: path).contents == remaining.map { "\($0)\n" }.joined())
        }
    }

    // MARK: What the system ssh makes of the accepted values

    #if os(macOS)
        private static let watched = ["proxycommand", "localcommand", "forwardagent", "stricthostkeychecking"]

        /// Writes a user config that sets some of the watched options, and the generated file.
        private static func prepareWatched(_ probe: SSHGProbe, _ spec: ConnectionSpec, knownHosts: String? = nil) throws
            -> SSHInvocation
        {
            try probe.writeUserConfig(
                "Port 2201\nLocalCommand from-config\nForwardAgent yes\nStrictHostKeyChecking no\n")
            return try prepare(probe, spec, knownHosts: knownHosts)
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
                        let ssh = try Self.prepareWatched(probe, target, knownHosts: path)
                        let result = try probe.read(ssh.controlMaster(.sftp))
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
                let ssh = try Self.prepareWatched(probe, .ssh(host: "target.example.com"))
                Self.expectWatchedOptions(try probe.read(ssh.exec(command)), proxyCommand: ["/usr/bin/false"])
            }
        }

        @Test func subsystemsLeaveTheHostAlone() throws {
            try SSHGProbe.run { probe in
                let ssh = try Self.prepareWatched(probe, .ssh(host: "target.example.com"))
                Self.expectWatchedOptions(try probe.read(ssh.subsystem("sftp")), proxyCommand: ["/usr/bin/false"])
            }
        }
    #endif
}
