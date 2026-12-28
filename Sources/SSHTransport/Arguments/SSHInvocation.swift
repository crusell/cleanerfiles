import VFS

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

    /// Throws `VFSError.nameInvalid` with the value that is not acceptable.
    public init(target: SSHTarget, paths: SSHRuntimePaths, homeDirectory: String) throws(VFSError) {
        guard SSHValidation.isFilePath(homeDirectory) else { throw .nameInvalid(homeDirectory) }
        guard SSHValidation.isHost(target.host) else { throw .nameInvalid(target.host) }
        if let port = target.port, !SSHValidation.isPort(port) { throw .nameInvalid(String(port)) }
        if let user = target.user, !SSHValidation.isUser(user) { throw .nameInvalid(user) }
        if let jumpHost = target.jumpHost, !SSHValidation.isJumpHost(jumpHost) { throw .nameInvalid(jumpHost) }

        func pathValue(_ path: String) throws(VFSError) -> String {
            let full = path.hasPrefix("~/") ? homeDirectory + path.dropFirst() : path
            guard SSHValidation.isFilePath(full) else { throw .nameInvalid(path) }
            return SSHValidation.optionValue(path: full)
        }

        host = target.host
        port = target.port.map { ["-p", String($0)] } ?? []
        user = target.user.map { ["-l", $0] } ?? []
        jumpHost = target.jumpHost.map { ["-J", $0] } ?? []
        if let path = target.agentSocketPath {
            agent = ["-o", "IdentityAgent=\(try pathValue(path))"]
        } else {
            agent = []
        }
        switch target.authentication {
        case .agent:
            authentication = []
        case .key(let path):
            authentication = ["-o", "IdentityFile=\(try pathValue(path))", "-o", "IdentitiesOnly=yes"]
        case .password, .askEachTime:
            authentication = [
                "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=keyboard-interactive,password",
                "-o", "PasswordAuthentication=yes", "-o", "KbdInteractiveAuthentication=yes",
            ]
        }
        self.paths = paths
        self.homeDirectory = homeDirectory
        useUserConfig = target.useUserConfig
    }

    /// The file that must exist at `SSHRuntimePaths.configFile` before any of the command lines runs.
    public func configFile(knownHostsFile: String) throws(VFSError) -> SSHConfigFile {
        guard SSHValidation.isFilePath(knownHostsFile) else { throw .nameInvalid(knownHostsFile) }
        return SSHConfigFile(
            knownHostsFile: knownHostsFile, homeDirectory: homeDirectory, useUserConfig: useUserConfig)
    }

    public func controlMaster() -> [String] {
        ["/usr/bin/ssh", "-M", "-N", "-S", paths.controlPath, "-F", paths.configFile]
            + port + user + jumpHost + agent + authentication + ["--", host]
    }

    public func subsystem(_ name: String) throws(VFSError) -> [String] {
        guard SSHValidation.isWord(name, ofLettersDigitsAnd: "._@-") else { throw .nameInvalid(name) }
        return channel + ["-s", "--", host, name]
    }

    /// `command` is a script for the remote shell. Quoting inside it is the caller's work.
    public func exec(_ command: String) throws(VFSError) -> [String] {
        // Without `--`, ssh also takes options from after the host. `--` stops that; the check is a second barrier.
        guard !command.isEmpty, !SSHValidation.looksLikeOption(command), !command.utf8.contains(0) else {
            throw .nameInvalid(command)
        }
        return channel + ["--", host, command]
    }

    public func terminal() -> [String] {
        [
            "/usr/bin/ssh", "-tt", "-F", paths.configFile, "-o", "ControlPath=\(paths.controlPath)",
            "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
        ] + port + user + ["--", host]
    }

    /// `ProxyCommand=/usr/bin/false` stops a channel from logging in by itself when the master has gone.
    private var channel: [String] {
        [
            "/usr/bin/ssh", "-S", paths.controlPath, "-F", paths.configFile, "-o", "ControlMaster=no",
            "-o", "RemoteCommand=none", "-o", "ProxyCommand=/usr/bin/false",
        ]
    }
}
