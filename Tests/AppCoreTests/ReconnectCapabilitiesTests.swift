import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A reconnect may bring another mode of the same connection, such as legacy SCP after its protocol was changed, so the
/// pane asks for the capabilities again and keeps the old ones until the answer comes.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ReconnectCapabilities {
    @Test("After a reconnect the capabilities are those of the new connection, without a navigation")
    func followsTheMode() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let pane = main.folders.first
        try await app.show(spec, in: main)
        try await observed({ pane.tab.capabilities?.limited }, where: { $0 == false })

        app.server.answerCapabilities { capabilities in
            var limited = capabilities
            limited.limited = true
            return limited
        }
        try await reconnect(spec, app, main)
        try await observed({ pane.tab.capabilities?.limited }, where: { $0 == true })
    }

    @Test("The old capabilities stay until the answer, and an older answer does not replace a newer one")
    func keepsAndOrders() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let pane = main.folders.first
        try await app.show(spec, in: main)
        try await observed({ pane.tab.capabilities?.limited }, where: { $0 == false })

        // The first question after this waits, also when its task is cancelled, and then says read-only; the second
        // says limited at once.
        let held = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let questions = Mutex(0)
        app.server.answerCapabilities { capabilities in
            var answer = capabilities
            if questions.withLock({
                $0 += 1
                return $0
            }) == 1 {
                await withCheckedContinuation { continuation in held.withLock { $0 = continuation } }
                answer.readOnly = true
            } else {
                answer.limited = true
            }
            return answer
        }
        try await reconnect(spec, app, main)
        try await until { held.withLock { $0 != nil } }
        #expect(pane.tab.capabilities?.limited == false, "The old ones stay while the question waits")

        try await reconnect(spec, app, main)
        try await observed({ pane.tab.capabilities?.limited }, where: { $0 == true })
        held.withLock { $0 }?.resume()
        try await until { app.server.calls(.capabilities).count >= 3 }
        try await app.engine.settle()
        try await Task.sleep(for: .milliseconds(100))
        #expect(pane.tab.capabilities?.limited == true && pane.tab.capabilities?.readOnly == false)
    }

    /// As the engine reports a lost connection, the user reconnects, and the engine connects again.
    private func reconnect(_ spec: ConnectionSpec, _ app: RemotePaneFixture, _ main: MainWindow) async throws {
        app.receive(.status(.interrupted))
        try await app.shows(.reconnecting(attempt: nil), main.folders.first)
        main.model.perform(.reconnect)
        try await app.finish(spec, pin: app.pin)
        try await app.shows(.content, main.folders.first)
    }
}
