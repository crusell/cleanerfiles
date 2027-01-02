import Foundation
import TestSupport
import Testing

/// The only test with a real keychain item: a local one of the check's own, in the app's access group.
@Suite(
    .needsDebugBundle,
    .enabled(
        if: DebugBundle.url.map {
            FileManager.default.fileExists(atPath: $0.appending(path: "Contents/embedded.provisionprofile").path)
        } ?? false, "needs a bundle built with PROVISIONING_PROFILE"),
    .timeLimit(.minutes(1)))
struct XPC_Engine_KeychainIsolation {
    /// `EngineProbe` stands for the engine: both are signed without entitlements, which `scripts/check-entitlements`
    /// checks, and the entitlement is all that the keychain goes by. The engine itself has no code that could ask.
    @Test func onlyTheAppGetsItsItem() async throws {
        let bundle = try #require(DebugBundle.url)
        let (status, accounts, answers) = try await onDedicatedThread {
            let input = Pipe()
            let start = ContinuousClock.now
            var accounts: [String] = []
            var answers: [String?] = []
            // The app adds, reads and updates the item before it prints the line, and deletes it afterwards.
            let app = try ProbeProcess.run(
                ["--keychain-check"], in: bundle, executable: "CleanerFiles", until: start + .seconds(50), input: input
            ) { line in
                let account = String(decoding: line, as: UTF8.self)
                accounts.append(account)
                // An error thrown from here would end the app before it has deleted its item.
                do {
                    _ = try ProbeProcess.run(
                        ["keychain", "--account", account], in: bundle, until: start + .seconds(30)
                    ) { answers.append(try JSONDecoder().decode(ProbeRun.Line.self, from: $0).message) }
                } catch {
                    answers.append("\(error)")
                }
                try? input.fileHandleForWriting.close()
            }
            return (app.status, accounts, answers)
        }
        #expect(status == 0, "The app says on its standard error what failed")
        #expect(accounts.count == 1)
        #expect(answers == ["missingEntitlement"])
    }
}
