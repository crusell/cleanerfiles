import Diagnostics
import Foundation
import VFS

/// The error table of protocols.md section 3.6. Every such failure has exit status 255, so only the text tells them
/// apart.
enum SSHFailure {
    enum Source: Sendable { case master, channel }

    /// What `ssh` itself says at the end, without the lines of proxies. Text before it can come from the server, such as
    /// a banner.
    private static let linesOfOneFailure = 2

    /// For an `ssh` that failed by itself (status 255), from the end of its standard error. `refusal` is what the user's
    /// own refusal means, and then the text does not count.
    ///
    /// The last line that a row knows decides, among the last two. A line that no row knows can follow it, such as
    /// `Connection to <address> port <n> timed out` after the line about the banner exchange. Within one line the order
    /// is: first the two lines of a proxy that ended (`stdio forwarding failed` and
    /// `Connection closed by UNKNOWN port 65535`), then the rows that name a cause, the banner exchange among them, and
    /// last the rows of a lost connection, `Connection closed by <address>` among them. So neither that row nor the
    /// proxy's takes a line from another.
    static func error(standardError: Data, status: Int32, source: Source, refusal: VFSError? = nil) -> VFSError {
        if let refusal { return refusal }
        // Split as bytes, because `\r\n` is a single `Character`.
        let lines = standardError.split(separator: UInt8(ascii: "\n"))
            .map { String(decoding: $0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0, as: UTF8.self) }
            .filter { line in
                !line.isEmpty && !line.contains("Failed to add the host to the list of known hosts")
                    && !line.contains("Warning: Permanently added")
            }
        var unknownLines = 0
        for (index, line) in lines.enumerated().reversed() where unknownLines < linesOfOneFailure {
            if isProxyEnd(line) {
                // On a mux client it is `ProxyCommand=/usr/bin/false`: the master is gone or refused the session.
                // On the master the jump host failed, and an earlier line says why.
                if source == .master { continue }
                let wasSessionRefused = lines[..<index].contains { $0.contains("Session open refused by peer") }
                return wasSessionRefused ? .serverBusy : .connectionLost
            }
            // A mux client never logs in, so there such a line comes from the remote command.
            if source == .master, let error = loginRow(line) { return error }
            if let error = connectionRow(line) { return error }
            unknownLines += 1
        }
        // No text at all: a mux client that lost its master says nothing. A proxy without a word: the same.
        guard let last = lines.last(where: { !isProxyEnd($0) }) else { return .connectionLost }
        return .other(domain: "ssh", code: Int(status), message: ServerText.cleaned(last))
    }

    private static func isProxyEnd(_ line: String) -> Bool {
        line.containsOne(of: "stdio forwarding failed", "Connection closed by UNKNOWN port 65535")
    }

    private static func loginRow(_ line: String) -> VFSError? {
        if line.containsOne(of: "Permission denied (", "Too many authentication failures") {
            return .authenticationFailed(reason: ServerText.cleaned(line))
        }
        if line.containsOne(
            of:
                "Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED", "REVOKED HOST KEY DETECTED")
        {
            return .hostKeyRejected
        }
        // The first also covers `Connection timed out during banner exchange`.
        if line.containsOne(of: "Connection timed out", "Operation timed out") { return .timedOut }
        if let prefix = line.range(of: "Could not resolve hostname ") {
            // The name, which may be the jump host's, ends at `: `. An IPv6 address has no space after a colon.
            let rest = line[prefix.upperBound...]
            let name = rest[..<(rest.range(of: ": ")?.lowerBound ?? rest.endIndex)]
            return .hostNotFound(ServerText.cleaned(String(name)))
        }
        if line.containsOne(of: "Connection refused") { return .connectionRefused }
        if line.containsOne(of: "Network is unreachable") { return unreachable(ENETUNREACH, line) }
        if line.containsOne(of: "No route to host") { return unreachable(EHOSTUNREACH, line) }
        return nil
    }

    private static func unreachable(_ code: Int32, _ line: String) -> VFSError {
        .other(domain: "network", code: Int(code), message: ServerText.cleaned(line))
    }

    private static func connectionRow(_ line: String) -> VFSError? {
        if line.containsOne(of: "Session open refused by peer") { return .serverBusy }
        if line.containsOne(of: "Connection reset", "Connection closed by", "Broken pipe", "closed by remote host")
            || (line.containsOne(of: "Timeout, server ") && line.containsOne(of: "not responding"))
        {
            return .connectionLost
        }
        return nil
    }
}

extension String {
    fileprivate func containsOne(of texts: String...) -> Bool { texts.contains { contains($0) } }
}
