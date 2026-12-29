import AppCore
import EngineProtocol
import Testing
import VFS

@MainActor
struct Unit_App_PromptCoordinator {
    @Test func everyQuestionIsRefused() async {
        let coordinator = PromptCoordinator()
        let id = ConnectionID()
        let credential = CredentialRequest(kind: .password, fileSystem: .connection(id), prompt: "Password:")
        guard case .cancelled = await coordinator.needCredential(credential) else {
            Issue.record("A secret from nowhere")
            return
        }
        let hostKey = HostKeyRequest(
            connection: id, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
            state: .unknown)
        #expect(await coordinator.confirmHostKey(hostKey) == .cancel)
        let certificate = CertificateRequest(
            connection: id, host: "example.org", port: 443, chain: [], problem: .untrustedIssuer)
        #expect(await coordinator.confirmCertificate(certificate) == .cancel)
    }
}
