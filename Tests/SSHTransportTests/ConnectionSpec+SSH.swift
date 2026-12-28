import VFS

extension ConnectionSpec {
    /// A connection with the given ssh options. The name is fixed, so that a bad host is an error of the host alone.
    static func ssh(
        _ proto: ConnectionProtocol = .sftp, host: String, port: UInt16? = nil, user: String? = nil,
        jumpHost: String = "", authentication: SSHAuthentication = .agent, keyPath: String? = nil,
        agentSocketPath: String = "", useUserConfig: Bool = true
    ) -> ConnectionSpec {
        var ssh = SSHOptions()
        ssh.authentication = authentication
        ssh.privateKeyPath = keyPath
        ssh.useUserConfig = useUserConfig
        ssh.agentSocketPath = agentSocketPath
        ssh.jumpHost = jumpHost
        var spec = ConnectionSpec(name: "n", protocol: proto, host: host)
        spec.port = port
        spec.user = user
        if proto == .scp {
            spec.options = .scp(ssh)
        } else {
            var options = SFTPOptions()
            options.ssh = ssh
            spec.options = .sftp(options)
        }
        return spec
    }
}
