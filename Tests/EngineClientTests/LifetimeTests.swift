import Foundation
import TestSupport
import Testing

/// The engine stays for 2 s after its last session, and then until its journal is closed (docs/architecture.md section
/// 5.1). That waits for the disk, for seconds if others keep it busy, so the upper limits are wide. Each probe has an
/// engine of its own, and only the process id from its hello line is looked at: other engines may belong to someone else.
@Suite(.needsDebugBundle, .serialized, .timeLimit(.minutes(2)))
struct XPC_Engine_Lifetime {
    @Test func theEngineOutlivesItsLastSessionByTwoSeconds() async throws {
        let hold = 15.0
        let (run, watch) = try await runAndWatch("sessions", "--count", "4", "--hold", "\(hold)")
        #expect(run.status == 0, "133 means that releasing or cancelling a session trapped")
        #expect(run.lines.map(\.kind) == ["hello", "hello", "hello", "hello", "closed"])
        #expect(Set(run.lines("hello").map(\.processID)).count == 1, "One engine serves all four sessions")

        let closed = Date(timeIntervalSince1970: try #require(run.lines("closed").first?.time))
        let gone = try #require(watch.firstGone, "The engine never ended: a session was not closed")
        #expect(gone.timeIntervalSince(closed) >= 1.5)
        #expect(gone.timeIntervalSince(closed) < hold, "The engine waited for the probe to quit")
        print("XPC_Engine_Lifetime: gone \(gone.timeIntervalSince(closed)) s after the last session")
        #expect(watch.hadRuntimeDirectory)
        #expect(try EngineWatch.runtimeDirectories(of: watch.engine).isEmpty)
    }

    /// XPC ends a session only when its outstanding replies have arrived, and each cancelled listing would take 10 s. So
    /// the engine ends in time only when every client has cancelled its listing.
    @Test func aConnectionWithAListingUnderWayEnds() async throws {
        let hold = 9.0
        let (run, watch) = try await runAndWatch("end-listing", "--hold", "\(hold)")
        #expect(run.status == 0, "133 means that releasing or cancelling a session trapped: \(run.lines)")
        #expect(
            run.lines("ended") == [
                .init(kind: "ended", name: "closed", batchCount: 1),
                .init(kind: "ended", name: "read", batchCount: 3),
                .init(kind: "ended", name: "dropped", batchCount: 1),
            ])

        let closed = Date(timeIntervalSince1970: try #require(run.lines("closed").first?.time))
        let gone = try #require(watch.firstGone, "The engine never ended: a session was not closed")
        #expect(gone.timeIntervalSince(closed) < hold, "The engine waited for a listing or for the probe to quit")
    }

    /// launchd kills the engine of a process that quits, so this engine cannot remove its runtime directory. The next
    /// one does that when it starts.
    @Test func noEngineIsLeftAfterTheProbe() async throws {
        let (run, watch) = try await runAndWatch("hello")
        #expect(run.status == 0)
        #expect(watch.firstGone != nil, "The engine never ended")
        if let alive = watch.lastAlive { #expect(alive.timeIntervalSince(run.quit) <= 5) }

        let next = try await ProbeRun.run(["hello"], in: #require(DebugBundle.url))
        #expect(next.status == 0)
        #expect(try EngineWatch.runtimeDirectories(of: watch.engine).isEmpty)
    }

    /// Watches the engine from the first hello line on.
    private func runAndWatch(_ scenario: String, _ options: String...) async throws -> (ProbeRun, EngineWatch) {
        let (watches, sink) = AsyncStream.makeStream(of: EngineWatch.self)
        let run = try await ProbeRun.run([scenario] + options, in: #require(DebugBundle.url)) { engine in
            Thread.detachNewThread { sink.yield(EngineWatch(untilGone: engine, for: 30)) }
        }
        try #require(!run.lines("hello").isEmpty, "\(run.lines)")
        let watch = await watches.first { _ in true }
        return (run, try #require(watch))
    }
}

/// What polling an engine process every 50 ms has shown. The times lean to the safe side, so a poll that is late on a
/// busy Mac cannot make the engine look too early or too late: the engine was alive at `lastAlive` or later, and it
/// was gone at `firstGone` or earlier.
private struct EngineWatch: Sendable {
    let engine: pid_t
    private(set) var lastAlive: Date?
    private(set) var firstGone: Date?
    private(set) var hadRuntimeDirectory = false

    /// Blocks its thread until the process has gone, or for `limit` seconds.
    init(untilGone engine: pid_t, for limit: TimeInterval) {
        self.engine = engine
        let end = Date(timeIntervalSinceNow: limit)
        while Date() < end {
            if !hadRuntimeDirectory { hadRuntimeDirectory = (try? Self.runtimeDirectories(of: engine))?.count == 1 }
            let before = Date()
            guard kill(engine, 0) == 0 else {
                firstGone = Date()
                return
            }
            lastAlive = before
            usleep(50_000)
        }
    }

    static func runtimeDirectories(of engine: pid_t) throws -> [String] {
        let parent = withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(PATH_MAX)) {
            confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) > 0 ? String(cString: $0.baseAddress!) : ""
        }
        return try FileManager.default.contentsOfDirectory(atPath: parent).filter { $0.hasPrefix("cfm-\(engine)-") }
    }
}
