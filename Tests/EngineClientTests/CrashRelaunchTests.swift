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

    /// Among many other launches an engine can need almost 10 s until its first answer. Killed then, it is too old for
    /// launchd to hold its relaunch, so another one is taken.
    @Test func aRequestAfterAnEarlyCrashIsHeldAndThePaneShowsTheWaiting() async throws {
        var relaunch = try await killEngine(afterHolding: 0)
        for _ in 0..<4 where relaunch.age > 7 {
            print("XPC_Engine_CrashRelaunch: too old for this test: \(relaunch)")
            relaunch = try await killEngine(afterHolding: 0)
        }
        try #require(relaunch.age <= 7, "No engine answered early enough: \(relaunch)")
        #expect(relaunch.milliseconds < 15_000)
        #expect(relaunch.panes.contains("waitingForService"), "\(relaunch)")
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

    /// Checks what holds for an engine of any age. The panes are those shown after the crash, and `age` is that of the
    /// killed engine in seconds.
    private func killEngine(
        afterHolding hold: Int
    ) async throws -> (age: Double, milliseconds: Double, panes: [String]) {
        let killed = Mutex<Date?>(nil)
        let started = Mutex<Date?>(nil)
        let run = try await ProbeRun.run(["relaunch", "--hold", "\(hold)"], in: #require(DebugBundle.url)) { engine in
            started.withLock { $0 = Self.start(of: engine) }
            killed.withLock { $0 = Date() }
            kill(engine, SIGKILL)
        }
        #expect(run.status == 0, "\(run.lines)")
        let interrupted = try #require(run.lines("interrupted").first)
        let time = Date(timeIntervalSince1970: try #require(interrupted.time))
        let end = try #require(killed.withLock { $0 })
        #expect(time.timeIntervalSince(end) < 1)
        let age = end.timeIntervalSince(try #require(started.withLock { $0 }))
        #expect(interrupted.name == "disconnected")

        let first = try #require(run.lines("hello").first)
        let relaunched = try #require(run.lines("relaunched").first)
        #expect(relaunched.processID != first.processID)
        #expect(relaunched.entries == 2_500)

        let crash = try #require(run.lines.firstIndex(of: interrupted))
        let panes = run.lines[crash...].filter { $0.kind == "pane" }.compactMap(\.name)
        #expect(panes.first == "reconnecting(attempt: nil)")
        #expect(panes.last == "content")
        return (age, try #require(relaunched.milliseconds), panes)
    }

    private static func start(of process: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000)
    }
}
