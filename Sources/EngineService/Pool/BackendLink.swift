import Foundation
import SSHTransport
import VFS

/// What a factory gets besides the connection.
struct BackendContext: Sendable {
    /// SHA-256 of the leaf certificate that the user accepted (security.md section 7.2).
    var certificatePin: Data?
    /// Nil when the engine has no runtime directory or no `hello` yet.
    var ssh: SSHTransportSettings?
    /// `EngineSettings.keepAliveSeconds`, as it is when the link is made.
    var keepAlive = Duration.seconds(30)
}

/// Makes the link of one connection. Does no I/O. One is registered per protocol.
typealias BackendFactory = @Sendable (ConnectionSpec, BackendContext) throws -> any BackendLink

/// What the sessions of one connection share: the ControlMaster for SSH, the secret for FTP, the URLSession for HTTP.
/// The pool makes one when it begins to connect and keeps it over reconnections until the connection is
/// `disconnected`.
protocol BackendLink: Sendable {
    /// One attempt. Called again after a loss; a link that still stands does not log in again.
    func connect(prompts: ConnectionPrompts) async throws
    /// Throws `serverBusy` when the server allows no more sessions. Can be called while other calls run.
    func openSession() async throws -> BackendSession
    /// Returns when the link is lost. A backend that notices a loss only with a request returns when the task is
    /// cancelled; the result then means nothing.
    func waitForLoss() async -> VFSError
    /// The command line of a terminal on this link. Starts nothing, and throws while the link does not stand.
    func terminalInvocation() async throws -> [String]
    /// Ends an attempt that runs, every session and every child process, within 1 s. Can be called more than once.
    func close() async
}

struct BackendSession: Sendable {
    let fileSystem: any FileSystem
    let close: @Sendable () async -> Void
    /// The backend knows that the session is of no use any more, whatever the error of the last request said.
    var isLost: @Sendable () async -> Bool = { false }
}

extension BackendLink {
    /// For a backend without a lasting connection: nothing is ever lost here.
    func waitForLoss() async -> VFSError {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3_600))
        }
        return .cancelled
    }

    /// For a server without a shell.
    func terminalInvocation() async throws -> [String] {
        throw VFSError.unsupported(operation: "openTerminalInfo")
    }
}
