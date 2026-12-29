import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// Target P10 of transfers.md section 21: from the opening of a journal with 100,000 pending items, that a killed engine
/// has left, to the first item that is performed. No result file yet: a later roadmap task owns that writer.
@Suite(.tags(.unit), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Transfer_Recovery {
    private static let itemCount = 100_000
    private static let engineBuild = "1"

    @Test("A queue of 100,000 pending items goes on within 2 s", arguments: [false, true])
    func oneJob(hasRestarted: Bool) async throws {
        try await measure("1 job", jobs: 1, failedPerJob: 0, hasRestarted: hasRestarted)
    }

    @Test("So does one of 100 jobs, some of whose items have failed and left partial data", arguments: [false, true])
    func manyJobs(hasRestarted: Bool) async throws {
        try await measure("100 jobs", jobs: 100, failedPerJob: 10, hasRestarted: hasRestarted)
    }

    private func measure(_ name: String, jobs: Int, failedPerJob: Int, hasRestarted: Bool) async throws {
        try await withJournalDirectory { directory in
            let killed = directory.appendingPathComponent("killed")
            try Self.leaveJournal(at: killed, jobs: jobs, failedPerJob: failedPerJob)
            let bootedAt = hasRestarted ? Date.distantFuture : .distantPast

            var totals: [Duration] = []
            var parts: [String: [Duration]] = [:]
            for run in 0..<5 {
                // Each run gets the journal as the killed engine left it.
                let copy = directory.appendingPathComponent("run-\(run)")
                try FileManager.default.copyItem(at: killed, to: copy)
                totals.append(try await Self.timeToFirstItem(copy, bootedAt))
                try FileManager.default.removeItem(at: copy)

                try FileManager.default.copyItem(at: killed, to: copy)
                for (part, time) in try await Self.timesOfParts(copy, bootedAt) {
                    parts[part, default: []].append(time)
                }
                try FileManager.default.removeItem(at: copy)
            }

            func median(_ times: [Duration]) -> Duration { times.sorted()[times.count / 2] }
            func text(_ time: Duration) -> String { "\(Int((time / .milliseconds(1)).rounded())) ms" }
            let total = median(totals)
            let details = parts.sorted { $0.key < $1.key }.map { "\($0.key) \(text(median($0.value)))" }
            print(
                """
                Perf_Transfer_Recovery: \(name), Mac \(hasRestarted ? "restarted" : "not restarted"): median of 5 runs \
                \(text(total)) to the first item (\(totals.map(text).joined(separator: ", "))); \
                \(details.joined(separator: ", "))
                """)
            if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
                #expect(total <= .seconds(2))
            }
        }
    }

    private static func timeToFirstItem(_ directory: URL, _ bootedAt: Date) async throws -> Duration {
        let first = Mutex<ContinuousClock.Instant?>(nil)
        let performer = FakePerformer(
            holds: true, script: { _ in first.withLock { $0 = $0 ?? .now } })
        let start = ContinuousClock.now
        let queue = try await TransferQueue.open(
            directory: directory, engineBuild: engineBuild, systemBootedAt: bootedAt, sessions: FakeSessions(),
            settings: EngineSettings(), clock: .system, performer: performer, onEvent: { _ in })
        await performer.started(1)
        await queue.loseEngine()
        return try #require(first.withLock { $0 }) - start
    }

    /// `itemsWithPartialData` is a part of `restore`.
    private static func timesOfParts(_ directory: URL, _ bootedAt: Date) async throws -> [String: Duration] {
        let clock = ContinuousClock()
        let stages = Recorder<ContinuousClock.Instant>()
        let journal = try Journal(
            directory: directory, engineBuild: engineBuild, systemBootedAt: bootedAt,
            openingHook: { _, _ in stages.append(.now) })
        let opened = clock.now
        _ = try journal.itemsWithPartialData()
        let read = clock.now
        let queue = TransferQueue(
            journal: journal, sessions: FakeSessions(), settings: EngineSettings(), clock: .system,
            performer: FakePerformer(holds: true), onEvent: { _ in })
        let made = clock.now
        try await queue.restore()
        let restored = clock.now
        await queue.loseEngine()
        return [
            "quick_check": stages.values[1] - stages.values[0], "opening transaction": opened - stages.values[1],
            "itemsWithPartialData": read - opened, "restore": restored - made,
        ]
    }

    /// Makes `directory` with the files of a journal that was not closed, log included. The first job was running, with
    /// four files on their way to a server.
    private static func leaveJournal(at directory: URL, jobs: Int, failedPerJob: Int) throws {
        let open = directory.deletingLastPathComponent().appendingPathComponent("open")
        let journal = try Journal(directory: open, engineBuild: engineBuild)
        let folder = try ["Users", "someone", "Documents", "Projects", "2026", "Photos"]
            .reduce(VFSPath.root) { try $0.appending($1) }
        let server = FileSystemID.connection(UUID())
        for number in 0..<jobs {
            let source = try folder.appending("Album \(number)")
            let destination = try VFSPath.root.appending("backup").appending("Album \(number)")
            var job = TransferJob(
                id: JobID(),
                spec: JobSpec(
                    operation: .copy(sources: [], destinationDirectory: Location(fileSystem: server, path: destination))
                ),
                queuePosition: number + 1, groupID: nil, createdAt: Date())
            let items = try (0..<itemCount / jobs + failedPerJob).map { index in
                let name = "IMG_\(index).jpg"
                let isRunning = number == 0 && index < 4
                let hasFailed = index >= itemCount / jobs
                return TransferItem(
                    item: JobItem(
                        id: journal.makeItemID(), jobID: job.job.id, kind: .file, action: .copy,
                        source: Location(fileSystem: .local, path: try source.appending(name)),
                        destination: Location(fileSystem: server, path: try destination.appending(name)), size: 4096,
                        bytesDone: 0, state: hasFailed ? .failed : isRunning ? .running : .pending,
                        lastError: hasFailed ? .timedOut : nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                        wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil),
                    tempName: hasFailed || isRunning ? FileName(raw: Data(".\(name).cfmpart".utf8)) : nil)
            }
            for item in items { job.add(item) }
            job.finishExpansion()
            if number == 0 { try job.move(to: .running, at: Date()) }
            try journal.add(job, items: items)
        }
        // While the journal is open, and nothing writes: what a killed process would leave.
        try FileManager.default.copyItem(at: open, to: directory)
        journal.close()
        try FileManager.default.removeItem(at: open)
    }
}
