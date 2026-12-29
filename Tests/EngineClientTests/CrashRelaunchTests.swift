import Foundation
import Synchronization
import TestSupport
import Testing

/// The engine is killed while the probe shows a folder of the debug connection (docs/testing.md section 12).
@Suite(.needsDebugBundle, .timeLimit(.minutes(2)))
struct XPC_Engine_CrashRelaunch {
    /// launchd holds the relaunch of an engine that ended less than 10 s after its start.
    @Test func anEngineThatHasRunForTenSecondsIsBackWithinTwoSeconds() async throws {
        let relaunch = try await killEngine(afterHolding: 11)
        #expect(relaunch.milliseconds < 2_000)
    }

    @Test func aRequestAfterAnEarlyCrashIsHeldAndThePaneShowsTheWaiting() async throws {
        let relaunch = try await killEngine(afterHolding: 0)
        #expect(relaunch.milliseconds < 15_000)
        #expect(relaunch.panes.contains("waitingForService"), "\(relaunch.panes)")
    }

    /// Checks what holds for an engine of any age. The panes are those shown after the crash.
    private func killEngine(afterHolding hold: Int) async throws -> (milliseconds: Double, panes: [String]) {
        let killed = Mutex<Date?>(nil)
        let run = try await ProbeRun.run(["relaunch", "--hold", "\(hold)"], in: #require(DebugBundle.url)) { engine in
            killed.withLock { $0 = Date() }
            kill(engine, SIGKILL)
        }
        #expect(run.status == 0, "\(run.lines)")
        let interrupted = try #require(run.lines("interrupted").first)
        let time = Date(timeIntervalSince1970: try #require(interrupted.time))
        #expect(time.timeIntervalSince(try #require(killed.withLock { $0 })) < 1)
        #expect(interrupted.name == "disconnected")

        let first = try #require(run.lines("hello").first)
        let relaunched = try #require(run.lines("relaunched").first)
        #expect(relaunched.processID != first.processID)
        #expect(relaunched.entries == 2_500)

        let crash = try #require(run.lines.firstIndex(of: interrupted))
        let panes = run.lines[crash...].filter { $0.kind == "pane" }.compactMap(\.name)
        #expect(panes.first == "reconnecting(attempt: nil)")
        #expect(panes.last == "content")
        return (try #require(relaunched.milliseconds), panes)
    }
}
