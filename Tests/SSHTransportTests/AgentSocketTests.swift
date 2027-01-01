import Foundation
import Testing
import VFS

@testable import SSHTransport

@Suite struct Unit_SSH_AgentSocket {
    @Test(
        arguments: [
            (nil, "/env", "/env"), (nil, nil, nil), (nil, "", nil), ("none", "/env", nil),
            ("SSH_AUTH_SOCK", "/env", "/env"), ("$SSH_AUTH_SOCK", "/env", "/env"), ("$OTHER", "/env", nil),
            ("/a b/agent", "/env", "/a b/agent"), ("/agent", nil, "/agent"),
        ] as [(String?, String?, String?)])
    func theAgentIsTheOneThatSSHTakes(identityAgent: String?, authSocket: String?, path: String?) {
        #expect(SSHAgentSocket.path(identityAgent: identityAgent, authSocket: authSocket) == path)
    }

    @Test func onlyAnAgentThatAnswersIsReachable() async throws {
        let folder = try Folder()
        let path = "\(folder.path)/agent"
        #expect(await SSHAgentSocket.failure(at: path) == unreachable(ENOENT))

        let listener = try #require(AskpassSocket.make())
        #expect(AskpassSocket.withAddress(path) { bind(listener.descriptor, $0, $1) } == 0)
        #expect(listen(listener.descriptor, 1) == 0)
        #expect(await SSHAgentSocket.failure(at: path) == nil)

        // An agent that was killed leaves its socket.
        close(listener.descriptor)
        #expect(await SSHAgentSocket.failure(at: path) == unreachable(ECONNREFUSED))
        #expect(
            await SSHAgentSocket.failure(at: "/\(String(repeating: "a", count: 200))") == unreachable(ENAMETOOLONG))
    }

    private func unreachable(_ code: Int32) -> VFSError {
        .other(domain: "ssh-agent", code: Int(code), message: "The SSH agent cannot be reached")
    }
}
