import SSHTransport
import VFS

/// One ControlMaster, and a channel on it for each session.
final class SSHLink: BackendLink {
    /// Opens the channel of one session and makes its file system.
    typealias OpenSession = @Sendable (any SSHChannelProvider) async throws -> BackendSession

    let transport: SSHProcessTransport
    private let spec: ConnectionSpec
    private let makeSession: OpenSession

    init(spec: ConnectionSpec, transport: SSHProcessTransport, openSession: @escaping OpenSession) {
        self.spec = spec
        self.transport = transport
        makeSession = openSession
    }

    /// With the peer check of this build.
    convenience init(spec: ConnectionSpec, settings: SSHTransportSettings, openSession: @escaping OpenSession) {
        #if CFM_ADHOC_PEERS
            // An ad hoc signature has no team that `cfm-askpass` could be checked against (security.md section 13.1).
            let transport = SSHProcessTransport(settings: settings, connection: spec.id, peerCheck: .none)
        #else
            let transport = SSHProcessTransport(settings: settings, connection: spec.id)
        #endif
        self.init(spec: spec, transport: transport, openSession: openSession)
    }

    func connect(prompts: ConnectionPrompts) async throws {
        // Starts nothing, and throws unless the master still stands.
        if (try? await transport.terminalInvocation()) != nil { return }
        try await transport.connect(spec, prompts: SSHPrompts(prompts: prompts))
    }

    func openSession() async throws -> BackendSession { try await makeSession(transport) }

    func waitForLoss() async -> VFSError {
        do {
            return try await transport.waitForLoss()
        } catch {
            return error as? VFSError ?? .connectionLost
        }
    }

    func close() async { await transport.disconnect() }
}
