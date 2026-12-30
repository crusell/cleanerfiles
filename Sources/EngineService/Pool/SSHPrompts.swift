import Diagnostics
import SSHTransport
import VFS

/// Hands the questions of `ssh` to the prompts of one connection attempt. Keeps no answer.
struct SSHPrompts: SSHPromptHandler {
    let prompts: ConnectionPrompts

    /// The app gets no path of a key: the text names it, and the classifier has compared the whole text.
    func answer(_ question: PromptClass, text: String) async -> Secret? {
        let kind: CredentialKind
        switch question {
        case .password: kind = .password
        case .keyPassphrase: kind = .keyPassphrase
        // Never answered from the Keychain and never remembered (security.md section 5.7).
        case .securityKeyPIN, .oneTimeCode, .unknown: kind = .oneTimeCode
        // The transport handles these itself.
        case .hostKey, .refusedHostKey, .notice: return nil
        }
        return try? await prompts.needCredential(kind, prompt: text)
    }

    /// Without an answer the attempt must end with `hostKeyRejected`.
    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
        (try? await prompts.confirmHostKey(request)) ?? .cancel
    }

    func hostKeyNotSaved(host: String, port: UInt16) async { prompts.hostKeyNotSaved(host: host, port: port) }

    func notice(_ text: String) async { prompts.notice(text) }
}
