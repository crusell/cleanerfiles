import EngineClient
import EngineProtocol
import Testing

struct Unit_Engine_EngineConnection {
    /// The test process has no bundle around it, so the service is not found. What needs a live session is proven by
    /// the XPC tier (docs/testing.md section 12).
    @Test(.timeLimit(.minutes(1)))
    func helloFailsWhenThereIsNoService() async {
        await #expect(throws: (any Error).self) {
            let hello = Hello(sshAuthSock: nil, supportDirectory: "", cacheDirectory: "", settings: EngineSettings())
            return try await EngineConnection().hello(hello)
        }
    }
}
