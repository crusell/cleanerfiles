import VFS

/// The whole environment of an `ssh` process (security.md section 5.6). Nothing is inherited.
public struct SSHEnvironment: Sendable {
    public let variables: [String: String]

    /// An empty `authSocket` means no agent, as it does to `ssh`.
    public init(
        homeDirectory: String, userName: String, authSocket: String?, askpassPath: String, askpassSocket: String,
        askpassToken: String
    ) throws(VFSError) {
        let authSocket = authSocket == "" ? nil : authSocket
        for path in [homeDirectory, authSocket, askpassPath, askpassSocket].compactMap({ $0 }) {
            guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw .nameInvalid(path) }
        }
        guard !userName.utf8.contains(0) else { throw .nameInvalid(userName) }
        // The token is a secret, so the error names the variable instead.
        guard !askpassToken.utf8.contains(0) else { throw .nameInvalid("CFM_ASKPASS_TOKEN") }

        var variables = Self.base(homeDirectory: homeDirectory)
        variables["USER"] = userName
        variables["LOGNAME"] = userName
        variables["SSH_ASKPASS"] = askpassPath
        variables["SSH_ASKPASS_REQUIRE"] = "force"
        variables["CFM_ASKPASS_SOCKET"] = askpassSocket
        variables["CFM_ASKPASS_TOKEN"] = askpassToken
        variables["SSH_AUTH_SOCK"] = authSocket
        self.variables = variables
    }

    /// Enough for an `ssh` that only talks to a master (`-O`).
    static func base(homeDirectory: String) -> [String: String] {
        ["HOME": homeDirectory, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
    }
}
