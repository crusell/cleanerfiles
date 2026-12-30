import Foundation
import TestSupport
import Testing

/// The engine sends at most 10 `jobProgress` per second for each job, and never drops or reorders `jobStateChanged`
/// (docs/transfers.md section 12). The probe takes the time when it reads an event.
@Suite(.needsDebugBundle, .timeLimit(.minutes(10)))
struct XPC_Engine_EventCoalescing {
    /// Just over 256 KiB, the limit of a small file (docs/transfers.md section 4.3): small files are saved in batches of
    /// 64, and a larger one is a saved change of its job, so an update, of its own.
    private static let fileSize = 256 * 1024 + 1
    /// Enough for more than 3 s. If a faster Mac needs less, raise this and not the floor below.
    private static let filesOfOneJob = 6_000

    @Test func aBusyJobKeepsToTheLimit() async throws {
        try await TransferTrees.withFolder { folder in
            let source = folder.appending(path: "source")
            let bytes = try await onDedicatedThread {
                try TransferTrees.makeSparseFiles(
                    Self.filesOfOneJob, size: Self.fileSize, seed: 1, in: source.path)
            }
            let run = try await Self.run(jobs: 1, source: source, in: folder)
            let job = try #require(Self.traces(of: run).first)
            let stall = try Self.stall(of: run)
            job.check(bytes: bytes, stall: stall)

            // The floor: without it the limit would hold for an engine that has little to say.
            let seconds = job.milliseconds / 1000
            let filesPerSecond = Double(job.events.last?.itemsDone ?? 0) / seconds
            #expect(seconds >= 3, "The load was too short to show the limit: raise the number of files")
            #expect(filesPerSecond >= 100, "The load had too few updates to show the limit")
            print(
                """
                XPC_Engine_EventCoalescing: 1 job: \(job.progress.count) jobProgress in \(seconds) s, at most \
                \(job.mostInOneSecond) in 1 s, \(filesPerSecond) files/s, stall \(stall) ms
                """)
        }
    }

    @Test func eachOfFiftyJobsKeepsToTheLimit() async throws {
        let count = 50
        let files = 200
        try await TransferTrees.withFolder { folder in
            let source = folder.appending(path: "source")
            try await onDedicatedThread {
                try TransferTrees.makeFolder(source.path)
                for index in 0..<count {
                    _ = try TransferTrees.makeSparseFiles(
                        files, size: Self.fileSize, seed: UInt64(index), in: source.path + "/job-\(index)")
                }
            }
            let run = try await Self.run(jobs: count, source: source, in: folder)
            let jobs = Self.traces(of: run)
            #expect(jobs.count == count)
            let stall = try Self.stall(of: run)
            for job in jobs { job.check(bytes: UInt64(files * Self.fileSize), stall: stall) }
            print(
                """
                XPC_Engine_EventCoalescing: \(count) jobs: \(jobs.map(\.progress.count).reduce(0, +)) jobProgress, at \
                most \(jobs.map(\.mostInOneSecond).max() ?? 0) in 1 s for one job, stall \(stall) ms
                """)
        }
    }

    /// Repeats a run in which the probe itself was held up: its times say nothing about the engine.
    private static func run(jobs: Int, source: URL, in folder: URL) async throws -> ProbeRun {
        for attempt in 1...3 {
            let destination = folder.appending(path: "destination-\(attempt)")
            try TransferTrees.makeFolder(destination.path)
            let run = try await TransferGate.shared.run(
                ["coalesce", "--source", source.path, "--destination", destination.path, "--jobs", "\(jobs)"],
                in: #require(DebugBundle.url), deadline: .seconds(180))
            try #require(run.status == 0, "\(run.lines.suffix(3))")
            let stall = try stall(of: run)
            if stall < 100 { return run }
            print("XPC_Engine_EventCoalescing: attempt \(attempt) had a stall of \(stall) ms")
        }
        throw MacIsTooBusy()
    }

    private struct MacIsTooBusy: Error, CustomStringConvertible {
        var description: String { "The Mac was too busy to measure: a 20 ms timer was 100 ms late in three runs" }
    }

    private static func stall(of run: ProbeRun) throws -> Double {
        try #require(run.lines("stall").first?.milliseconds)
    }

    /// One for each job that was submitted. No event may name anything else, such as the aggregate.
    private static func traces(of run: ProbeRun) -> [JobTrace] {
        let events = run.lines.filter { $0.kind == "jobProgress" || $0.kind == "jobStateChanged" }
        let submitted = run.lines("submitted").compactMap(\.job)
        #expect(Set(events.map(\.job)).subtracting(submitted) == [], "Events of jobs that nobody has submitted")
        #expect(run.lines("otherEvent") == [])
        return submitted.map { job in
            JobTrace(events: events.filter { $0.job == job }, listed: run.lines("listed").first { $0.job == job })
        }
    }
}

/// The events of one job, in the order in which they came.
private struct JobTrace {
    let events: [ProbeRun.Line]
    /// What `listJobs` said when all jobs had ended.
    let listed: ProbeRun.Line?

    /// The states that can follow each state (docs/transfers.md section 5).
    private static let nextStates: [String: Set<String>] = [
        "queued": ["running", "paused", "cancelled"],
        "running": ["paused", "waitingForConnection", "completed", "completedWithErrors", "failed", "cancelled"],
        "paused": ["queued", "cancelled"],
        "waitingForConnection": ["running", "paused", "cancelled"],
    ]
    private static let terminal: Set = ["completed", "completedWithErrors", "failed", "cancelled"]

    var progress: [ProbeRun.Line] { events.filter { $0.kind == "jobProgress" } }
    var changes: [ProbeRun.Line] { events.filter { $0.kind == "jobStateChanged" } }

    /// From the first event to the last.
    var milliseconds: Double { (events.last?.milliseconds ?? 0) - (events.first?.milliseconds ?? 0) }

    /// The most `jobProgress` in any half-open window of 1 s. The fullest window can start at one of them.
    var mostInOneSecond: Int {
        let times = progress.compactMap(\.milliseconds)
        return times.map { start in times.count { $0 >= start && $0 < start + 1000 } }.max() ?? 0
    }

    /// `stall` is how late the probe itself was, in milliseconds.
    func check(bytes: UInt64, stall: Double, sourceLocation: SourceLocation = #_sourceLocation) {
        // The engine sends them at least 100 ms apart. One that is read late can come into the second of the ten after
        // it, so a probe that was held up allows one more.
        #expect(mostInOneSecond <= (stall < 25 ? 10 : 11), sourceLocation: sourceLocation)
        #expect(Double(progress.count) <= (milliseconds / 100 + 1).rounded(.up), sourceLocation: sourceLocation)

        // A change can come with the state of the one before, for its folders or its counters.
        for (change, next) in zip(changes, changes.dropFirst()) {
            #expect(
                change.state == next.state || Self.nextStates[change.state ?? ""]?.contains(next.state ?? "") == true,
                "\(change) before \(next)", sourceLocation: sourceLocation)
            #expect(
                change.itemsDone ?? 0 <= next.itemsDone ?? -1 && change.itemsTotal ?? 0 <= next.itemsTotal ?? -1
                    && change.bytesDone ?? 0 <= next.bytesDone ?? 0 && change.bytesTotal ?? 0 <= next.bytesTotal ?? 0,
                "\(change) before \(next)", sourceLocation: sourceLocation)
        }

        let ends = changes.filter { Self.terminal.contains($0.state ?? "") }
        #expect(ends.count == 1, "\(ends)", sourceLocation: sourceLocation)
        #expect(events.last?.kind == "jobStateChanged", sourceLocation: sourceLocation)
        #expect(events.last?.state == "completed", sourceLocation: sourceLocation)
        #expect(events.last?.bytesDone == bytes, sourceLocation: sourceLocation)
        #expect(listed?.state == "completed", sourceLocation: sourceLocation)
        #expect(listed?.bytesDone == bytes, sourceLocation: sourceLocation)
    }
}
