import TestSupport
import Testing
import VFS

@testable import SSHTransport

@Suite(.tags(.unit))
struct Unit_SSH_ConnectionLoss {
    @Test func waitingWithoutAConnectionThrows() async {
        let transport = SSHProcessTransport(
            settings: SSHTransportSettings(
                runtimeDirectory: "/nonexistent", knownHosts: KnownHostsStore(path: "/nonexistent/known_hosts"),
                homeDirectory: "/nonexistent", userName: "test", authSocket: nil, askpassPath: "/nonexistent/askpass"),
            connection: ConnectionID())
        await #expect(throws: VFSError.connectionLost) { try await transport.waitForLoss() }
    }
}
