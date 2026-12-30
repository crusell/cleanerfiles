import EngineClient
import EngineProtocol
import VFS

/// Answers the questions of the engine (ui.md section 8). For now it refuses each one: `PromptQueue` can hold them, but
/// the sheets for credentials and trust come with M3-T11.
@MainActor
public final class PromptCoordinator: EngineRequestHandler {
    nonisolated public init() {}

    public func needCredential(_ request: CredentialRequest) async -> CredentialReply { .cancelled }
    public func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision { .cancel }
    public func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision { .cancel }
}
