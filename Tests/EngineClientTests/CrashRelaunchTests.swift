import Foundation
import Synchronization
import TestSupport
import Testing

/// The engine is killed while the probe shows a folder of the debug connection, or while it copies a folder
/// (docs/testing.md section 12).
@Suite(.needsDebugBundle, .timeLimit(.minutes(10)))
struct XPC_Engine_CrashRelaunch {
    /// Enough that the job is far from its end when the engine is killed.
    private static let files = 20_000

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

    @Test func aTransferGoesOnInTheNextEngine() async throws {
        try await TransferTrees.withFolder { folder in
            let source = folder.appending(path: "source")
            let destination = folder.appending(path: "destination")
            let bytes = try await onDedicatedThread {
                try TransferTrees.makeFolder(source.path)
                try TransferTrees.makeFolder(destination.path)
                return try TransferTrees.makeSmallFiles(Self.files, seed: 2, in: source)
            }
            let run = try await TransferGate.shared.run(
                ["crash-transfer", "--source", source.path, "--destination", destination.path, "--hold", "11"],
                in: #require(DebugBundle.url), deadline: .seconds(180)
            ) { engine in kill(engine, SIGKILL) }
            try #require(run.status == 0, "\(run.lines)")

            let killed = try #require(run.lines("hello").first)
            let relaunched = try #require(run.lines("relaunched").first)
            let milliseconds = try #require(relaunched.milliseconds)
            let done = try #require(relaunched.itemsDone)
            print("XPC_Engine_CrashRelaunch: listJobs took \(milliseconds) ms, \(done) items were done")
            #expect(relaunched.processID != killed.processID)
            #expect(milliseconds < 2_000)
            #expect(done >= (try #require(killed.itemsDone)), "The journal has lost items that were done")
            try #require(
                ["queued", "running"].contains(relaunched.state),
                "The job had ended before the crash, so this shows nothing: raise the number of files. \(relaunched)")

            let finished = try #require(run.lines("finished").first)
            #expect(finished.state == "completed")
            #expect(finished.bytesDone == bytes)
            let copy = destination.appending(path: "source")
            #expect(try await onDedicatedThread { try TransferTrees.differences(source, copy) } == [])
        }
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
