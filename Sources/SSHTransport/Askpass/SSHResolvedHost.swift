/// What `ssh -G` prints about one host: the names that `ssh` will use in its prompts. The arguments come from
/// `SSHInvocation.resolve()` and `resolve(jumpHost:)`.
public struct SSHResolvedHost: Sendable, Equatable {
    let user: String
    /// The name in prompts: `HostKeyAlias` if it is set, otherwise the resolved host name.
    let name: String
    /// Absolute paths. One with a `%` token is left out, because `ssh -G` does not expand it.
    let keyPaths: [String]
    /// Every one is an argument for `SSHInvocation.resolve(jumpHost:)`.
    public let jumpHosts: [String]
    /// A `ProxyCommand` may run an `ssh` of its own, and nothing tells which host that one asks about.
    let usesProxyCommand: Bool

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
        self.name = name
        keyPaths = (values["identityfile"] ?? []).compactMap { value in
            let parts = value.split(separator: "%%", omittingEmptySubsequences: false)
            guard !parts.contains(where: { $0.contains("%") }) else { return nil }
            let path = parts.joined(separator: "%")
            return path.utf8.starts(with: "~/".utf8) ? homeDirectory + path.dropFirst() : path
        }
        jumpHosts = (values["proxyjump"] ?? []).filter { $0 != "none" }
            .flatMap { $0.split(separator: ",").map(String.init) }
        usesProxyCommand = values["proxycommand"].map { $0 != ["none"] } ?? false
    }
}
