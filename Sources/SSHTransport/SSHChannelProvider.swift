import Diagnostics
import Foundation
import VFS

/// Byte channels to one server (protocols.md section 3.1). The SFTP and SCP backends use nothing else of the transport,
/// so that a library implementation can take the place of the `ssh` subprocesses.
public protocol SSHChannelProvider: Sendable {
    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws
    /// "sftp".
    func openSubsystem(_ name: String) async throws -> any SSHChannel
    /// `command` goes to the server byte for byte, so a path in it need not be UTF-8.
    func openExec(_ command: [UInt8]) async throws -> any SSHChannel
    /// The argument list for the terminal.
    func terminalInvocation() async throws -> [String]
    func disconnect() async
}

extension SSHChannelProvider {
    /// For a command that is text.
    public func openExec(_ command: String) async throws -> any SSHChannel {
        try await openExec(Array(command.utf8))
    }
}

/// Standard input, output and error of one channel.
public protocol SSHChannel: Sendable {
    func write(_ data: Data) async throws
    func read(upTo count: Int) async throws -> Data?
    func readError() async -> Data
    /// The remote exit status, or 255 for a transport failure.
    func close() async -> Int32
}

/// Answers what `ssh` asks while it connects. Every text went through `ServerText.cleaned`.
public protocol SSHPromptHandler: Sendable {
    /// The text for `ssh`, or nil when the user refuses, which ends the attempt. The task is cancelled when `ssh` no
    /// longer waits. Never a question about a host key.
    func answer(_ question: PromptClass, text: String) async -> Secret?
    /// Whether to trust the key of the target or of a jump host. The task is cancelled when nobody waits any more. A
    /// decision that does not fit the state of the key counts as `cancel`.
    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision
    /// The connection stands, but a key that the user trusts could not be saved. Needs no answer. No text, because the
    /// engine writes none for the user.
    func hostKeyNotSaved(host: String, port: UInt16) async
    /// The event `connectionNotice`: needs no answer.
    func notice(_ text: String) async
}
