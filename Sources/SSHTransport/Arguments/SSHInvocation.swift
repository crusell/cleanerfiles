import VFS

/// The channel that the master itself carries (protocols.md section 3.2, "Lifetime of the master").
public enum SSHMasterChannel: Sendable, CaseIterable { case sftp, cat }

/// Every `ssh` command line of one connection. This is the only place that builds one, and nothing gets in
/// without a check: `ssh` would read a value that begins with `-` as an option.
public struct SSHInvocation: Sendable {
    private let host: String
    private let port: [String]
    private let user: [String]
    private let jumpHost: [String]
    private let agent: [String]
    private let authentication: [String]
    private let paths: SSHRuntimePaths
    private let homeDirectory: String
    private let useUserConfig: Bool

    /// Throws `VFSError.nameInvalid` with the name of the field that is not acceptable, never with its value, which
    /// may be a pasted secret. The same holds for the methods below.
    public init(spec: ConnectionSpec, paths: SSHRuntimePaths, homeDirectory: String) throws(VFSError) {
        try spec.validate()
        guard let options = spec.options.ssh else { throw .nameInvalid(ConnectionField.options.rawValue) }
        guard homeDirectory.isAbsoluteSSHPath else { throw .nameInvalid("homeDirectory") }

        func pathValue(_ path: String) -> String {
            SSHQuoting.optionValue(path: path.expandingTilde(to: homeDirectory))
        }

        host = spec.host
        port = spec.port.map { ["-p", String($0)] } ?? []
        user = spec.user.map { ["-l", $0] } ?? []
        jumpHost = options.jumpHost.isEmpty ? [] : ["-J", options.jumpHost]
        agent = options.agentSocketPath.isEmpty ? [] : ["-o", "IdentityAgent=\(pathValue(options.agentSocketPath))"]
        switch options.authentication {
        case .agent:
            authentication = []
        case .key:
            guard let path = options.privateKeyPath else {
                throw .nameInvalid(ConnectionField.privateKeyPath.rawValue)
            }
            authentication = [
                "-o", "IdentityFile=\(pathValue(path))", "-o", "IdentitiesOnly=yes",
                // A user's config may turn public keys off.
                "-o", "PubkeyAuthentication=yes",
                "-o", "PreferredAuthentications=publickey,keyboard-interactive,password",
            ]
        case .password, .askEachTime:
            authentication = [
                "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes",
            ]
        }
        self.paths = paths
        self.homeDirectory = homeDirectory
        useUserConfig = options.useUserConfig
    }

    /// The file that must exist at `SSHRuntimePaths.configFile` before any of the command lines runs. A scratch file
    /// is for a key that is trusted for one connection only (security.md section 6.2).
    public func configFile(
        knownHostsFile: String, scratchKnownHostsFile: String? = nil, keepAliveInterval: Duration = .seconds(30)
    ) throws(VFSError) -> SSHConfigFile {
        guard knownHostsFile.isAbsoluteSSHPath else { throw .nameInvalid("knownHostsFile") }
        guard scratchKnownHostsFile?.isAbsoluteSSHPath != false else { throw .nameInvalid("scratchKnownHostsFile") }
        return SSHConfigFile(
            knownHostsFile: knownHostsFile, scratchKnownHostsFile: scratchKnownHostsFile,
            homeDirectory: homeDirectory, useUserConfig: useUserConfig, keepAliveInterval: keepAliveInterval)
    }

    /// Not with `-N`: such a master outlives an engine that is killed. It carries `channel` on a pipe of ours instead,
    /// and ends when the pipe closes. The options before `-p` keep a user's config away from that pipe.
    ///
    /// Behind a proxy, `ConnectTimeout` also counts while the jump host's `ssh` waits for the user, so it must be long.
    /// Not `none`: that leaves the value of the `-F` file in force. A second jump host's `ssh` still has that one.
    public func controlMaster(_ channel: SSHMasterChannel, behindProxy: Bool = false) -> [String] {
        let start = [
            "/usr/bin/ssh", "-M", "-T", "-S", paths.controlPath, "-F", paths.configFile,
            "-o", "RemoteCommand=none", "-o", "StdinNull=no",
        ]
        let timeout = behindProxy ? ["-o", "ConnectTimeout=86400"] : []
        let carried =
            switch channel {
            case .sftp: ["-s", "--", host, "sftp"]
            case .cat: ["-o", "SessionType=default", "--", host, "cat"]
            }
        return start + timeout + port + user + jumpHost + agent + authentication + carried
    }

    /// Makes `ssh` print, without a connection, what it would use for the master: input for `SSHResolvedHost`.
    public func resolve(_ channel: SSHMasterChannel) -> [String] {
        // The master's own arguments, because a `Match` in the user's config can look at them.
        ["/usr/bin/ssh", "-G"] + controlMaster(channel).dropFirst()
    }

    /// The same for one of `SSHResolvedHost.jumpHosts`: `[user@]host[:port]` or a URI. It is split here because, as a
    /// URI, `ssh` would refuse an IPv6 address and read a `+` as a space.
    public func resolve(jumpHost: String) -> [String] {
        // `-N` for the user's config: the real one runs with `-W`, which has no session either.
        let command = ["/usr/bin/ssh", "-G", "-N", "-F", paths.configFile]
        if jumpHost.hasPrefix("ssh://") { return command + ["--", jumpHost] }
        var host = jumpHost[...]
        var options: [String] = []
        if let at = host.lastIndex(of: "@") {
            options += ["-l", String(host[..<at])]
            host = host[host.index(after: at)...]
        }
        let isBracketed = host.first == "["
        if let colon = host.lastIndex(of: ":"), !isBracketed || host[..<colon].last == "]" {
            options += ["-p", String(host[host.index(after: colon)...])]
            host = host[..<colon]
        }
        if isBracketed { host = host.dropFirst().dropLast() }
        return command + options + ["--", String(host)]
    }

    /// `ssh -O <command>` for a control socket. It reads no configuration of the user.
    static func control(_ command: String, controlPath: String) -> [String] {
        // ssh wants a host, but a control path without tokens does not depend on it.
        ["/usr/bin/ssh", "-F", "/dev/null", "-S", controlPath, "-O", command, "--", "x"]
    }

    public func subsystem(_ name: String) throws(VFSError) -> [String] {
        guard name[...].isWord(allowing: "._@-") else { throw .nameInvalid("subsystem") }
        return channel + ["-s", "--", host, name]
    }

    /// `command` is a script for the remote shell, as bytes: it can hold a path that is not UTF-8. `ssh` sends a single
    /// command argument to the server unchanged. Quoting inside it is the caller's work.
    public func exec(_ command: [UInt8]) throws(VFSError) -> [[UInt8]] {
        // Without `--`, ssh also takes options from after the host. `--` stops that; the check is a second barrier.
        guard !command.isEmpty, command.first != UInt8(ascii: "-"), !command.contains(0) else {
            throw .nameInvalid("command")
        }
        return (channel + ["-o", "SessionType=default", "--", host]).map { Array($0.utf8) } + [command]
    }

    /// As `exec(_:)` for a command that is text.
    public func exec(_ command: String) throws(VFSError) -> [String] {
        try exec(Array(command.utf8)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// A login shell. A command for the remote shell can be added as one more argument, because nothing of the user's
    /// config is in its place.
    public func terminal() -> [String] {
        [
            "/usr/bin/ssh", "-tt", "-F", paths.configFile, "-o", "ControlPath=\(paths.controlPath)",
            "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
            "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "SessionType=default",
        ] + port + user + ["--", host]
    }

    /// `ProxyCommand=/usr/bin/false` stops a channel from logging in by itself when the master has gone. The other
    /// options keep a user's config from putting a terminal, `/dev/null` or no session at all between our pipes and
    /// the server.
    private var channel: [String] {
        [
            "/usr/bin/ssh", "-T", "-S", paths.controlPath, "-F", paths.configFile, "-o", "ControlMaster=no",
            "-o", "RemoteCommand=none", "-o", "StdinNull=no", "-o", "ProxyCommand=/usr/bin/false",
        ]
    }
}

extension String {
    /// By bytes, as in `validate()`: to `hasPrefix`, a combining mark after the "/" would hide the "~/", and ssh would
    /// then expand it.
    func expandingTilde(to homeDirectory: String) -> String {
        utf8.starts(with: "~/".utf8) ? homeDirectory + dropFirst() : self
    }
}
