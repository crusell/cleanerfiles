import Diagnostics
import Foundation
import VFS

/// Byte channels to one server (protocols.md section 3.1). The SFTP and SCP backends use nothing else of the transport,
/// so that a library implementation can take the place of the `ssh` subprocesses.
public protocol SSHChannelProvider: Sendable {
    func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws
    /// "sftp".
    func openSubsystem(_ name: String) async throws -> any SSHChannel
    func openExec(_ command: String) async throws -> any SSHChannel
    /// The argument list for the terminal.
    func terminalInvocation() async throws -> [String]
    func disconnect() async
}

/// Standard input, output and error of one channel.
public protocol SSHChannel: Sendable {
    func write(_ data: Data) async throws
    func read(upTo count: Int) async throws -> Data?
    func readError() async -> Data
    /// The remote exit status, or 255 for a transport failure.
    func close() async -> Int32
}

/// Answers what `ssh` asks while it connects. Both texts went through `ServerText.cleaned`.
public protocol SSHPromptHandler: Sendable {
    /// The text for `ssh`, or nil when the user refuses, which ends the attempt. The task is cancelled when `ssh` no
    /// longer waits.
    func answer(_ question: PromptClass, text: String) async -> Secret?
    /// The event `connectionNotice`: needs no answer.
    func notice(_ text: String) async
}
