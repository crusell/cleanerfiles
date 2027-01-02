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
    @Sendable static func transport(
        _ spec: ConnectionSpec, _ settings: SSHTransportSettings, keepAlive: Duration
    ) -> SSHProcessTransport {
        #if CFM_ADHOC_PEERS
            // An ad hoc signature has no team that `cfm-askpass` could be checked against (security.md section 13.1).
            let peerCheck = AskpassPeerCheck.none
        #else
            let peerCheck = AskpassPeerCheck.sameTeam
        #endif
        return SSHProcessTransport(
            settings: settings, connection: spec.id, peerCheck: peerCheck, keepAliveInterval: keepAlive)
    }

    func connect(prompts: ConnectionPrompts) async throws {
        // Starts nothing, and throws unless the master still stands.
        if (try? await transport.terminalInvocation()) != nil { return }
        try await transport.connect(spec, prompts: SSHPrompts(prompts: prompts))
    }

    func openSession() async throws -> BackendSession { try await makeSession(transport) }

    func waitForLoss() async -> VFSError { await transport.waitForLoss() }

    func terminalInvocation() async throws -> [String] { try await transport.terminalInvocation() }

    func close() async { await transport.disconnect() }
}
