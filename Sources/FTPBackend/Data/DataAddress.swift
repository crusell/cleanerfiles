import NIOCore

/// Where a passive data connection goes: the peer of the control connection, with the port that the server named.
/// An address in the reply is never used (security.md section 4.2).
func passiveTarget(peer: SocketAddress, port: Int) -> SocketAddress {
    // A copy, so that an IPv6 link-local address keeps its scope.
    var target = peer
    target.port = port
    return target
}

/// The argument of `EPRT` (RFC 2428): `|1|address|port|`, or `|2|...` for IPv6, without a scope.
func extendedPortArgument(of address: SocketAddress, port: Int) -> String {
    // A TCP socket always has an IP address.
    "|\(address.protocol == .inet6 ? 2 : 1)|\(address.ipAddress ?? "")|\(port)|"
}

/// The argument of `PORT`: `h1,h2,h3,h4,p1,p2`. nil for IPv6, which `PORT` cannot name.
func portArgument(of address: SocketAddress, port: Int) -> String? {
    guard case .v4 = address, let host = address.ipAddress else { return nil }
    return "\(host.replacing(".", with: ",")),\(port / 256),\(port % 256)"
}
