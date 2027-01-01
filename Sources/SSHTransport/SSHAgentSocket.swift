import Foundation
import Synchronization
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

    static let unreachable = "The SSH agent cannot be reached"

    /// Connects and hangs up. Returns the error when nobody answers within `limit`, and at once when the task is
    /// cancelled. `connect` returns an `errno`. It has a thread of its own, which may outlive the call: the system may
    /// first ask the user for access to the folder of another app.
    static func failure(
        at path: String, within limit: Duration, connect: @escaping @Sendable (String) -> Int32 = connectionError
    ) async -> VFSError? {
        let answer = FirstAnswer()
        let timer = Task {
            try await Task.sleep(for: limit)
            answer.give(ETIMEDOUT)
        }
        defer { timer.cancel() }
        let code = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.wait(continuation)
                Thread.detachNewThread { answer.give(connect(path)) }
            }
        } onCancel: {
            answer.give(ECANCELED)
        }
        return code == 0 ? nil : .other(domain: "ssh-agent", code: Int(code), message: unreachable)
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

/// Takes the first of several answers, also one that comes before anybody waits.
private final class FirstAnswer: Sendable {
    private struct State {
        var code: Int32?
        var continuation: CheckedContinuation<Int32, Never>?
    }

    private let state = Mutex(State())

    func give(_ code: Int32) {
        let waiting = state.withLock { state -> CheckedContinuation<Int32, Never>? in
            guard state.code == nil else { return nil }
            state.code = code
            return state.continuation
        }
        waiting?.resume(returning: code)
    }

    func wait(_ continuation: CheckedContinuation<Int32, Never>) {
        let code = state.withLock { state in
            state.continuation = continuation
            return state.code
        }
        if let code { continuation.resume(returning: code) }
    }
}
