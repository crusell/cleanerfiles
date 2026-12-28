import Testing
import XPC

@testable import EngineClient

struct Unit_Engine_EngineConnection {
    /// The test process has no bundle around it, so the service is not found. What needs a live session is proven by
    /// the XPC tier (docs/testing.md section 12).
    @Test func thereIsNoConnectionWithoutAService() {
        #expect(throws: XPCRichError.self) {
            try EngineConnection(onEvent: { _ in }, onRequest: { _, _, _ in }, onInterruption: {})
        }
    }
}
