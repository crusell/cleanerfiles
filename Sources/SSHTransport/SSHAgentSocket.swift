import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The agent of the target's `ssh`. To `ssh`, one that it cannot reach is no error: it only says `Permission denied` in
/// the end (protocols.md section 3.4).
enum SSHAgentSocket {
    /// The path as `ssh` chooses it, or nil when it will use no agent. `identityAgent` is the value that `ssh -G` prints,
    /// with `~` and `%` tokens expanded, and `authSocket` the `SSH_AUTH_SOCK` of its environment.
    static func path(identityAgent: String?, authSocket: String?) -> String? {
        let path =
            switch identityAgent {
            case nil, "SSH_AUTH_SOCK", "$SSH_AUTH_SOCK": authSocket
            case "none": String?.none
            // Our `ssh` has no other variable that could name a socket.
            case .some(let value): value.hasPrefix("$") ? nil : value
            }
        return path == "" ? nil : path
    }

    /// Connects and hangs up. Returns the error when nobody answers. On a thread of its own, because the system may ask
    /// the user for access to the folder of another app first.
    static func failure(at path: String) async -> VFSError? {
        let code: Int32 = await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: connectionError(path)) }
        }
        guard code != 0 else { return nil }
        return .other(domain: "ssh-agent", code: Int(code), message: "The SSH agent cannot be reached")
    }

    private static func connectionError(_ path: String) -> Int32 {
        guard let socket = AskpassSocket.make() else { return errno }
        defer { close(socket.descriptor) }
        guard let result = AskpassSocket.withAddress(path, { connect(socket.descriptor, $0, $1) }) else {
            return ENAMETOOLONG
        }
        return result == 0 ? 0 : errno
    }
}
