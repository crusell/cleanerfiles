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
        #expect(await failure(at: path) == unreachable(ENOENT))

        let listener = try #require(AskpassSocket.make())
        defer { close(listener.descriptor) }
        #expect(AskpassSocket.withAddress(path) { bind(listener.descriptor, $0, $1) } == 0)
        // An agent that was killed leaves such a socket. A listener that is closed here would not do: a program that
        // another test starts at that moment has a copy of it until its exec, and the system goes on accepting.
        #expect(await failure(at: path) == unreachable(ECONNREFUSED))

        #expect(listen(listener.descriptor, 1) == 0)
        #expect(await failure(at: path) == nil)
        #expect(
            await failure(at: "/\(String(repeating: "a", count: 200))") == unreachable(ENAMETOOLONG))
    }

    /// As while the system asks the user for access.
    @Test(.timeLimit(.minutes(1))) func aCallThatHangsEndsWithTheLimitAndWithTheTask() async {
        let hang = DispatchSemaphore(value: 0)
        defer { for _ in 0..<2 { hang.signal() } }
        let connect: @Sendable (String) -> Int32 = { _ in
            hang.wait()
            return 0
        }
        #expect(
            await SSHAgentSocket.failure(at: "/a", within: .milliseconds(20), connect: connect)
                == unreachable(ETIMEDOUT))

        let task = Task { await SSHAgentSocket.failure(at: "/a", within: .seconds(600), connect: connect) }
        task.cancel()
        #expect(await task.value == unreachable(ECANCELED))
    }

    private func failure(at path: String) async -> VFSError? {
        await SSHAgentSocket.failure(at: path, within: .seconds(30))
    }

    private func unreachable(_ code: Int32) -> VFSError {
        .other(domain: "ssh-agent", code: Int(code), message: "The SSH agent cannot be reached")
    }
}
