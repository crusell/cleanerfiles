import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = ItemCopy.chunkSize
private let one = bytes(600_000, seed: 1)
private let two = bytes(600_000, seed: 2)

/// Lets a call go on only when the test says so, also if its task is cancelled.
private struct Barrier: Sendable {
    private let gate = Gate()

    func pass() async { await Task { [gate] in await gate.pass() }.value }
    func reached() async { await gate.reached() }
    func open() { gate.open() }
}

private func contents(of directory: URL) throws -> [String: Data] {
    var result: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
        result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
    }
    return result
}

/// transfers.md sections 14.2 and 14.3: the end of a queue whose journal refuses a write, and the next one in the same
/// process.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RecoveryHalt: SchedulerFixtures {
    private func job(_ source: String, to folder: String = "to", on destination: FileSystemID) throws -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at(source))],
                destinationDirectory: try .at(folder, on: destination)))
    }

    @Test func afterAFullDiskEveryJobIsDoneOnce() async throws {
        let near = try await memory([])
        try await near.make(["one": .file(one), "two": .file(two), "small": .file(Data("small".utf8))])
        let server = InMemoryFileSystem(id: far)
        try await server.make(["to": .directory])
        let mayPass = Watched(false)
        let waiting = Watched(0)
        let recorded = RecordingFileSystem(
            HookedFileSystem(
                wrapped: server,
                beforeWrite: { written in
                    guard written >= 2 * chunk, !mayPass.value else { return }
                    waiting.update { $0 += 1 }
                    await mayPass.wait { $0 }
                    try Task.checkCancellation()
                }))
        let recordedNear = RecordingFileSystem(near)
        let sessions = FakeSessions([recordedNear, recorded])
        try await withJournalDirectory { directory in
            let first = try await openQueue(
                in: directory, sessions: sessions, itemPerformer: DataPath(), runningItems: 1)
            #expect(first.problems.isEmpty)
            var jobs = [try await first.queue.submit(job("small", on: far))]
            #expect(try await first.end(of: jobs[0]).state == .completed)
            jobs.append(try await first.queue.submit(job("one", on: far)))
            await waiting.wait { $0 == 1 }
            jobs.append(try await first.queue.submit(job("two", on: far)))

            // The disk of the journal is full, and the copy is in the middle.
            await first.queue.beforeEachWrite { [diskFull] in throw diskFull }
            await #expect(throws: diskFull) { try await first.queue.pause(jobs[2]) }
            #expect(first.problems == [.journalUnavailable(.insufficientSpace)])
            await first.queue.waitUntilStopped()
            #expect(try await server.content("to/one") == nil)

            // The old queue does nothing more, also when the disk has room again.
            await first.queue.beforeEachWrite {}
            let count = { [recorded.calls.count, recordedNear.calls.count, first.writes.value] }
            let counts = count()
            let left = try contents(of: directory)
            #expect(left[Journal.fileName] != nil)
            let old = first.queue
            let commands: [@Sendable () async throws -> Void] = [
                { [jobs] in try await old.pause(jobs[1]) }, { [jobs] in try await old.resume(jobs[1]) },
                { [jobs] in try await old.cancel(jobs[1]) }, { [jobs] in try await old.retryFailed(jobs[1]) },
                { [jobs] in try await old.removeJobs([jobs[0]]) }, { try await old.raiseConflictsAgain() },
                { [jobs] in try await old.reorder(jobs[2], before: jobs[1]) }, { try await old.restore() },
                { try await old.submit(JobSpec(operation: .delete(targets: []))) },
            ]
            for command in commands { await #expect(throws: diskFull) { try await command() } }
            await old.sessionsChanged()
            await old.update(EngineSettings())
            await #expect(throws: DatabaseError.self) { try await old.shutDown() }
            await old.waitUntilStopped()
            #expect(first.problems.count == 1)
            #expect(try contents(of: directory) == left)

            // Still full. It can be tried again and again.
            for _ in 0..<2 {
                let events = Watched<[Reported]>([])
                await #expect(throws: DatabaseError.self) {
                    _ = try await openQueue(
                        in: directory, sessions: sessions, engineBuild: String(repeating: "x", count: 500_000),
                        events: events,
                        openingHook: { stage, database in
                            if stage == .connected { try database.execute("PRAGMA max_page_count = 1") }
                        })
                }
                #expect(events.problems == [.journalUnavailable(.insufficientSpace)])
                #expect(try contents(of: directory)[Journal.fileName] == left[Journal.fileName])
            }
            #expect(count() == counts)

            mayPass.update { $0 = true }
            let second = try await openQueue(in: directory, sessions: sessions, itemPerformer: DataPath())
            for job in jobs.dropFirst() {
                let end = try await second.end(of: job)
                #expect(end.state == .completed && end.counters.itemsDone == 1)
            }
            #expect(await second.queue.wait { $0.isEmpty })
            #expect(second.problems.isEmpty)
            for job in jobs {
                #expect(
                    (first.changes.value + second.changes.value).count { $0.id == job && $0.state == .completed } == 1)
            }
            #expect(try await second.queue.jobs().map(\.state) == [.completed, .completed, .completed])
            #expect(
                try await server.tree("to")
                    == ["one": .file(one), "two": .file(two), "small": .file(Data("small".utf8))])
        }
    }

    /// No job runs, so nothing samples the progress.
    @Test func anIdleQueueSaysOnceThatItHasHalted() async throws {
        try await withJournalDirectory { directory in
            let test = try await openQueue(
                in: directory, sessions: FakeSessions(), performer: FakePerformer(holds: true), runningItems: 1)
            let jobs = [
                try await test.queue.submit(spec(), items: [file("a", to: far)]),
                try await test.queue.submit(spec(), items: [file("b")]),
            ]
            await test.performer.started(1)
            for job in jobs { try await test.queue.pause(job) }
            // The performer ends only when the second for the pause is over.
            #expect(
                await test.queue.wait {
                    test.time.advance(by: .seconds(1))
                    return $0.runs.isEmpty
                })
            await test.queue.beforeEachWrite { throw DatabaseError(code: 8) }
            for _ in 0..<2 {
                await #expect(throws: DatabaseError(code: 8)) { try await test.queue.resume(jobs[0]) }
            }
            #expect(test.problems == [.journalUnavailable(.readOnly)])
            // It could write again, but then the next engine would trust what is not in the journal.
            await test.queue.beforeEachWrite {}
            await #expect(throws: DatabaseError(code: 8)) { try await test.queue.markCleanShutdown() }
            await test.queue.waitUntilStopped()
        }
    }

    // MARK: Waiting for the end

    /// `copyfile` holds in its progress call, where it cannot see that its task was cancelled.
    @Test func aCopyThatIsHeldByAPauseEndsToo() async throws {
        let near = try await memory([])
        try await near.make(["from": .directory, "from/f": .file(one), "to": .directory])
        let barrier = Barrier()
        var recorded = RecordingFileSystem(near)
        recorded.reports = [UInt64(chunk), UInt64(2 * chunk)]
        recorded.before = { if $0.operation == .copyWithinFileSystem { await barrier.pass() } }
        let sessions = FakeSessions([recorded])
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: sessions, itemPerformer: DataPath())
            let id = try await first.queue.submit(job("from/f", on: .local))
            await barrier.reached()
            try await first.queue.pause(id)
            barrier.open()
            #expect(await first.queue.wait { $0.runs.contains { $0.isHeld } })

            await first.queue.beforeEachWrite { [diskFull] in throw diskFull }
            await #expect(throws: diskFull) { try await first.queue.resume(id) }
            await first.queue.waitUntilStopped()
            #expect(await first.queue.wait { $0.runs.isEmpty })
            #expect(try await near.content("to/f") == nil)

            let second = try await openQueue(in: directory, sessions: sessions, itemPerformer: DataPath())
            #expect(try await second.state(of: id) == .paused)
            try await second.queue.resume(id)
            #expect(try await second.end(of: id).state == .completed)
            #expect(try await near.tree("to") == ["f": .file(one)])
        }
    }

    enum Late: CaseIterable, Sendable { case run, lister, cleanUp, markerSweep }

    /// None of them reacts to being cancelled.
    @Test(arguments: Late.allCases)
    func theJournalIsClosedOnlyWhenTheLastTaskHasEnded(_ late: Late) async throws {
        let barrier = Barrier()
        var source = RecordingFileSystem(try await memory([TreeNode("a", .directory([small("x"), small("y")]))]))
        source.before = { if late == .lister, $0.operation == .stat { await barrier.pass() } }
        let server = InMemoryFileSystem(id: far)
        try await server.make(["in": .directory])
        var recorded = RecordingFileSystem(server)
        recorded.before = { if late == .markerSweep, isMarker($0.paths.first) { await barrier.pass() } }
        let performer = FakePerformer(
            holds: late == .cleanUp,
            script: { work in
                if late == .run { await barrier.pass() }
                if late == .cleanUp { try await savePart(work) }
            }, discard: { _ in if late == .cleanUp { await barrier.pass() } })
        let sessions = FakeSessions([source, recorded])
        try await withJournalDirectory { directory in
            var test = try await openQueue(in: directory, sessions: sessions, performer: performer)
            let id: JobID
            switch late {
            case .run: id = try await test.queue.submit(spec(), items: [file("f", to: far)])
            case .lister: id = try await test.queue.submit(copy("a"))
            case .cleanUp:
                id = try await test.queue.submit(spec(), items: [file("f", to: far)])
                try await test.items(of: id) { $0[0].tempName != nil }
                try await test.queue.cancel(id)
            case .markerSweep:
                sessions.setStatus(of: far, isConnected: false)
                id = try await test.queue.submit(copy("a"))
                try await test.queue.pause(id)
                await test.queue.loseEngine()
                test = try await openQueue(in: directory, sessions: sessions, performer: performer)
                sessions.setStatus(of: far)
                try await test.queue.cancel(id)
            }
            await barrier.reached()
            // Only one write is refused. What comes late must not be saved all the same.
            let hasFailed = Once()
            await test.queue.beforeEachWrite { [diskFull] in if hasFailed.first() { throw diskFull } }
            await #expect(throws: diskFull) { try await test.queue.haltByAWrite() }
            let left = try await test.queue.items(of: id)

            let isClosed = Watched(false)
            let stopping = Task { [queue = test.queue] in
                await queue.waitUntilStopped()
                isClosed.update { $0 = true }
            }
            for _ in 0..<1000 { await Task.yield() }
            #expect(!isClosed.value)
            #expect(try await test.queue.items(of: id) == left)
            barrier.open()
            await stopping.value
            await #expect(throws: DatabaseError.self) { try await test.queue.items(of: id) }

            let next = try await openQueue(in: directory, sessions: sessions, resumesInterruptedTransfers: false)
            #expect(try await next.queue.items(of: id).count == left.count)
            await next.queue.loseEngine()
        }
    }

    // MARK: Opening

    @Test func aDamagedJournalIsReplacedAndNewJobsRun() async throws {
        try await withJournalDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let damaged = Data(repeating: 0x5A, count: 10_000)
            try damaged.write(to: directory.appendingPathComponent(Journal.fileName))
            let test = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(test.problems.count == 1)
            guard case .journalReplaced(let path)? = test.problems.first else {
                Issue.record("not replaced")
                return
            }
            #expect(path.contains("journal-corrupt-20010101T000000Z.sqlite"))
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == damaged)
            let id = try await test.queue.submit(spec(), items: files(2))
            #expect(try await test.end(of: id).state == .completed)
            await test.queue.loseEngine()

            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(next.problems.isEmpty)
            #expect(try await next.queue.jobs().map(\.id) == [id])
            await next.queue.loseEngine()
        }
    }

    /// The file is no database, and the disk refuses a new one. A later start finds nothing left to report.
    @Test func theOldPathIsReportedAlsoWithoutANewJournal() async throws {
        try await withJournalDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let damaged = Data(repeating: 0x5A, count: 10_000)
            try damaged.write(to: directory.appendingPathComponent(Journal.fileName))
            let events = Watched<[Reported]>([])
            let openings = Watched(0)
            await #expect(throws: diskFull) {
                _ = try await openQueue(
                    in: directory, sessions: FakeSessions(), events: events,
                    openingHook: { [diskFull] stage, _ in
                        guard stage == .connected else { return }
                        openings.update { $0 += 1 }
                        if openings.value == 2 { throw diskFull }
                    })
            }
            #expect(events.problems.count == 2)
            #expect(events.problems.last == .journalUnavailable(.insufficientSpace))
            let old = try #require(events.problems.first?.oldJournal)
            #expect(try Data(contentsOf: URL(fileURLWithPath: old)) == damaged)

            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(next.problems.isEmpty)
            let id = try await next.queue.submit(spec(), items: files(1))
            #expect(try await next.end(of: id).state == .completed)
            await next.queue.loseEngine()
        }
    }

    enum Unreadable: String, CaseIterable, Sendable {
        case job = "UPDATE job_specs SET spec = x'00'"
        case item = "UPDATE items SET source = x'00'"
    }

    /// Leaves a job with a row that the opening of the journal does not read, only the restore. Returns its rows.
    private func leaveUnreadableRow(_ row: Unreadable, in directory: URL) async throws -> [[Database.Value]] {
        let first = try await openQueue(
            in: directory, sessions: FakeSessions(), performer: FakePerformer(holds: true), runningItems: 1)
        let id = try await first.queue.submit(spec(), items: files(2))
        try await first.queue.pause(id)
        await first.queue.loseEngine()
        let path = directory.appendingPathComponent(Journal.fileName).path
        let database = try Database(path: path)
        try database.execute(row.rawValue)
        database.close()
        return try rows(of: path)
    }

    private func rows(of journal: String) throws -> [[Database.Value]] {
        let database = try Database(path: journal)
        defer { database.close() }
        return try database.run("SELECT job_id, spec FROM job_specs")
            + database.run("SELECT id, job_id, source, destination FROM items ORDER BY id")
    }

    @Test(arguments: Unreadable.allCases)
    func aJournalWithARowThatCannotBeReadIsReplaced(_ row: Unreadable) async throws {
        try await withJournalDirectory { directory in
            let left = try await leaveUnreadableRow(row, in: directory)

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(second.problems.count == 1)
            let old = try #require(second.problems.first?.oldJournal)
            #expect(old.hasSuffix("/journal-corrupt-20010101T000000Z.sqlite"))
            #expect(left.count == 3)
            #expect(try rows(of: old) == left)
            #expect(try await second.queue.jobs().isEmpty)
            let id = try await second.queue.submit(spec(), items: files(1))
            #expect(try await second.end(of: id).state == .completed)
            await second.queue.loseEngine()

            let third = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(third.problems.isEmpty)
            #expect(try await third.queue.jobs().map(\.id) == [id])
            await third.queue.loseEngine()
        }
    }

    @Test func anUnreadableJournalWithoutANewOneIsReportedToo() async throws {
        try await withJournalDirectory { directory in
            let left = try await leaveUnreadableRow(.item, in: directory)
            let file = directory.appendingPathComponent(Journal.fileName)
            let problems = Watched<[QueueProblem]>([])
            await #expect(throws: DatabaseError.self) {
                _ = try await TransferQueue.open(
                    directory: directory, engineBuild: "1", systemBootedAt: .distantPast, sessions: FakeSessions(),
                    settings: EngineSettings(), clock: ManualClock().engineClock, performer: FakePerformer(),
                    onEvent: { event in
                        guard case .queueProblem(let problem) = event else { return }
                        problems.update { $0.append(problem) }
                        // Something is in the way of the new journal.
                        if problem.oldJournal != nil {
                            try? FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
                        }
                    })
            }
            #expect(problems.value.count == 2)
            guard case .journalUnavailable(.other(domain: "SQLite", _, message: ""))? = problems.value.last else {
                Issue.record("\(problems.value)")
                return
            }
            let old = try #require(problems.value.first?.oldJournal)
            #expect(try rows(of: old) == left)

            try FileManager.default.removeItem(at: file)
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(next.problems.isEmpty)
            #expect(try await next.queue.jobs().isEmpty)
            await next.queue.loseEngine()
        }
    }

    /// The opening went well, and the first write after it did not. Nothing stays open.
    @Test func aRestoreThatFailsIsReportedOnceAndCanBeRepeated() async throws {
        try await withJournalDirectory { directory in
            let first = try await openQueue(
                in: directory, sessions: FakeSessions(),
                performer: FakePerformer(script: { try findNameTaken(.fileExists, $0) }))
            let id = try await first.queue.submit(spec(), items: files(1))
            _ = try await first.conflicts(1)
            await first.queue.loseEngine()

            // The restore has to move the job, which waits for the user, to `running`.
            func setRefusal(_ refuses: Bool) throws {
                let database = try Database(path: directory.appendingPathComponent(Journal.fileName).path)
                try database.execute(
                    refuses
                        ? """
                        CREATE TRIGGER refuse BEFORE UPDATE ON jobs WHEN NEW.state = 'running'
                        BEGIN SELECT RAISE(ABORT, 'no'); END
                        """ : "DROP TRIGGER refuse")
                database.close()
            }
            try setRefusal(true)
            let events = Watched<[Reported]>([])
            await #expect(throws: DatabaseError.self) {
                _ = try await openQueue(in: directory, sessions: FakeSessions(), events: events)
            }
            #expect(events.problems.count == 1)
            guard case .journalUnavailable(.other(domain: "SQLite", _, message: ""))? = events.problems.first else {
                Issue.record("\(events.problems)")
                return
            }
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy {
                    !$0.contains("corrupt")
                })
            try setRefusal(false)
            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(try await second.state(of: id) == .running)
            await second.queue.loseEngine()
        }
    }
}

extension QueueProblem {
    /// The path, if the journal was replaced.
    fileprivate var oldJournal: String? { if case .journalReplaced(let path) = self { path } else { nil } }
}

extension TransferQueue {
    fileprivate func markCleanShutdown() throws { try journal.markCleanShutdown() }

    /// Asks for a write that changes nothing, as any command does that finds the journal's disk full.
    fileprivate func haltByAWrite() throws {
        do {
            try journal.reposition([])
        } catch {
            halt(error)
            throw error
        }
    }
}
