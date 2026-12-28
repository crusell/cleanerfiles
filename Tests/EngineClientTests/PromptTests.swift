import TestSupport
import Testing

/// The engine asks the app while it connects the debug connection (docs/testing.md section 12).
@Suite(.needsDebugBundle, .timeLimit(.minutes(2)))
struct XPC_Engine_EngineRequests {
    @Test func theEngineAsksAndGoesOnWithTheAnswer() async throws {
        let run = try await ProbeRun.run(["prompts"], in: #require(DebugBundle.url))
        #expect(run.status == 0, "\(run.lines)")
        #expect(
            run.lines.map { [$0.kind, $0.name, $0.message].compactMap(\.self).joined(separator: " ") } == [
                // `connect` waits, and before each answer the app sends another request and gets its reply.
                "asked needCredential", "asked confirmHostKey", "asked confirmCertificate", "connected file-000000",
                // An answer that never comes. The line after the error means that `requestCancelled` has arrived.
                "asked needCredential", "late authenticationFailed handler cancelled",
                // The connection is dropped while the app thinks.
                "asked confirmHostKey", "dropped cancelled handler cancelled",
            ])
    }
}
