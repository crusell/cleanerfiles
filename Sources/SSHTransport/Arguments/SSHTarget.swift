/// How the user chose to log in. The options each choice adds are in protocols.md section 3.4.
public enum SSHAuthentication: Sendable, Equatable {
    case agent
    case key(path: String)
    case password
    case askEachTime
}

/// Where to connect, as the user or an imported connection gave it. Nothing here is checked: `SSHInvocation` does that.
public struct SSHTarget: Sendable, Equatable {
    public var host: String
    public var port: Int?
    public var user: String?
    public var jumpHost: String?  // [user@]host[:port]
    public var authentication: SSHAuthentication
    public var agentSocketPath: String?
    public var useUserConfig: Bool

    public init(
        host: String, port: Int? = nil, user: String? = nil, jumpHost: String? = nil,
        authentication: SSHAuthentication = .agent, agentSocketPath: String? = nil, useUserConfig: Bool = true
    ) {
        self.host = host
        self.port = port
        self.user = user
        self.jumpHost = jumpHost
        self.authentication = authentication
        self.agentSocketPath = agentSocketPath
        self.useUserConfig = useUserConfig
    }
}
