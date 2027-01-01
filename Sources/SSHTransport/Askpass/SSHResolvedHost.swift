import VFS

/// What `ssh -G` prints about one host: the names that `ssh` will use in its prompts. The arguments come from
/// `SSHInvocation.resolve(_:)` and `resolve(jumpHost:)`.
public struct SSHResolvedHost: Sendable, Equatable {
    let user: String
    /// The name in prompts: `HostKeyAlias` if it is set, otherwise the resolved host name.
    let name: String
    let port: UInt16
    /// The name in known_hosts, in lower case: `HostKeyAlias` without a port, otherwise `host` or `[host]:port`.
    let knownHostsName: String
    /// Absolute paths. One with a `%` token is left out, because `ssh -G` does not expand it.
    let keyPaths: [String]
    /// `IdentityAgent`, for `SSHAgentSocket`.
    let identityAgent: String?
    /// Every one is an argument for `SSHInvocation.resolve(jumpHost:)`.
    public let jumpHosts: [String]
    /// The way to this host may lead over hosts that are not in `jumpHosts`: a `ProxyCommand` may run an `ssh` of its
    /// own, and `ssh -G` expands neither a `%` token in a `ProxyJump` nor what the shell replaces when `ssh` runs it.
    let hasUnknownProxy: Bool
    var isBehindProxy: Bool { !jumpHosts.isEmpty || hasUnknownProxy }

    /// Nil when the user or the host name is missing. `homeDirectory` replaces the `~` that `ssh -G` leaves in the
    /// path of a key.
    public init?(output: String, homeDirectory: String) {
        var values: [Substring: [String]] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[parts[0], default: []].append(String(parts[1]))
        }
        guard let user = values["user"]?.first,
            let name = values["hostkeyalias"]?.first ?? values["hostname"]?.first
        else { return nil }
        self.user = user
        // `ssh -G` leaves capitals in an IPv6 address, but the prompts have none.
        self.name = name.lowercased()
        port = values["port"]?.first.flatMap(UInt16.init) ?? SSHOptions.defaultPort
        knownHostsName = values["hostkeyalias"] != nil ? self.name : KnownHost.pattern(host: self.name, port: port)
        keyPaths = (values["identityfile"] ?? []).compactMap { value in
            let parts = value.split(separator: "%%", omittingEmptySubsequences: false)
            guard !parts.contains(where: { $0.contains("%") }) else { return nil }
            return parts.joined(separator: "%").expandingTilde(to: homeDirectory)
        }
        identityAgent = values["identityagent"]?.first
        let jumps = (values["proxyjump"] ?? []).filter { $0 != "none" }
            .flatMap { $0.split(separator: ",").map(String.init) }
        jumpHosts = jumps.filter { $0[...].isWord(allowing: "._+@:/[]-") }
        hasUnknownProxy = jumpHosts != jumps || values["proxycommand"].map { $0 != ["none"] } ?? false
    }
}
