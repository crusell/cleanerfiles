import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let day: TimeInterval = 24 * 60 * 60

private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: seconds)
}

private struct Refused: Error {}

/// As version 1 of the engine made it. Never to be changed.
private let version1 = """
    CREATE TABLE IF NOT EXISTS meta (
        schema_version INTEGER NOT NULL,
        engine_build TEXT NOT NULL,
        clean_shutdown INTEGER NOT NULL,
        last_opened_at REAL NOT NULL
    ) STRICT;
    CREATE TABLE jobs (
        id BLOB PRIMARY KEY NOT NULL,
        priority_class TEXT NOT NULL,
        queue_position INTEGER NOT NULL,
        group_id BLOB,
        state TEXT NOT NULL,
        pause_reason TEXT,
        expansion_complete INTEGER NOT NULL,
        items_total INTEGER NOT NULL,
        items_done INTEGER NOT NULL,
        items_failed INTEGER NOT NULL,
        items_skipped INTEGER NOT NULL,
        bytes_total INTEGER NOT NULL,
        bytes_done INTEGER NOT NULL,
        pending_decisions INTEGER NOT NULL,
        remembered_choices BLOB NOT NULL,
        summary BLOB,
        created_at REAL NOT NULL,
        started_at REAL,
        finished_at REAL
    ) STRICT;
    CREATE TABLE job_specs (
        job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        spec BLOB NOT NULL
    ) STRICT;
    CREATE TABLE items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        parent_item_id INTEGER,
        kind TEXT NOT NULL,
        action TEXT NOT NULL,
        source BLOB,
        destination BLOB,
        temp_name BLOB,
        source_snapshot BLOB,
        size INTEGER NOT NULL,
        bytes_done INTEGER NOT NULL,
        state TEXT NOT NULL,
        step TEXT NOT NULL,
        attempts INTEGER NOT NULL,
        remove_source_after INTEGER NOT NULL,
        last_error BLOB,
        conflict BLOB,
        result_path BLOB,
        was_server_side INTEGER NOT NULL,
        verification BLOB NOT NULL,
        warnings BLOB NOT NULL,
        previous_attributes BLOB,
        result_snapshot BLOB,
        direct_partial INTEGER NOT NULL,
        updated_at REAL NOT NULL
    ) STRICT;
    CREATE INDEX items_by_job_and_state ON items (job_id, state);
    CREATE INDEX items_by_parent ON items (parent_item_id);
    CREATE TABLE pending_dirs (
        item_id INTEGER PRIMARY KEY REFERENCES items (id) ON DELETE CASCADE,
        job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        source BLOB NOT NULL,
        depth INTEGER NOT NULL
    ) STRICT;
    """

/// As version 2 of the engine made it. Never to be changed.
private let version2 = """
    CREATE TABLE IF NOT EXISTS meta (
        schema_version INTEGER NOT NULL,
        engine_build TEXT NOT NULL,
        clean_shutdown INTEGER NOT NULL,
        last_opened_at REAL NOT NULL
    ) STRICT;
    CREATE TABLE jobs (
        id BLOB PRIMARY KEY NOT NULL,
        priority_class TEXT NOT NULL,
        queue_position INTEGER NOT NULL,
        group_id BLOB,
        state TEXT NOT NULL,
        pause_reason TEXT,
        expansion_complete INTEGER NOT NULL,
        items_total INTEGER NOT NULL,
        items_done INTEGER NOT NULL,
        items_failed INTEGER NOT NULL,
        items_skipped INTEGER NOT NULL,
        bytes_total INTEGER NOT NULL,
        bytes_done INTEGER NOT NULL,
        pending_decisions INTEGER NOT NULL,
        remembered_choices BLOB NOT NULL,
        summary BLOB,
        created_at REAL NOT NULL,
        started_at REAL,
        finished_at REAL,
        expansion_failure BLOB
    ) STRICT;
    CREATE TABLE job_specs (
        job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        spec BLOB NOT NULL
    ) STRICT;
    CREATE TABLE items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        parent_item_id INTEGER,
        kind TEXT NOT NULL,
        action TEXT NOT NULL,
        source BLOB,
        destination BLOB,
        temp_name BLOB,
        source_snapshot BLOB,
        size INTEGER NOT NULL,
        bytes_done INTEGER NOT NULL,
        state TEXT NOT NULL,
        step TEXT NOT NULL,
        attempts INTEGER NOT NULL,
        remove_source_after INTEGER NOT NULL,
        last_error BLOB,
        conflict BLOB,
        result_path BLOB,
        was_server_side INTEGER NOT NULL,
        verification BLOB NOT NULL,
        warnings BLOB NOT NULL,
        previous_attributes BLOB,
        result_snapshot BLOB,
        direct_partial INTEGER NOT NULL,
        updated_at REAL NOT NULL,
        was_interrupted INTEGER NOT NULL DEFAULT 0,
        distrusts_partial_data INTEGER NOT NULL DEFAULT 0
    ) STRICT;
    CREATE INDEX items_by_job_and_state ON items (job_id, state);
    CREATE INDEX items_by_parent ON items (parent_item_id);
    CREATE TABLE pending_dirs (
        item_id INTEGER PRIMARY KEY REFERENCES items (id) ON DELETE CASCADE,
        job_id BLOB NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
        source BLOB NOT NULL,
        depth INTEGER NOT NULL
    ) STRICT;
    """

extension URL {
    fileprivate var journal: URL { appendingPathComponent(Journal.fileName) }
    fileprivate var journalLog: URL { appendingPathComponent(Journal.fileName + "-wal") }

}

private func observer(_ directory: URL) throws -> Database { try Database(path: directory.journal.path) }

/// Every row of every table, and the tables themselves.
private func dump(_ directory: URL) throws -> [[[Database.Value]]] {
    let database = try observer(directory)
    defer { database.close() }
    return try ["sqlite_schema", "meta", "jobs", "job_specs", "items", "pending_dirs"].map {
        try database.run("SELECT * FROM \($0) ORDER BY rowid")
    }
}

/// The last run of the journal began at 100.
private let before = date(100)
private let bootedBefore = date(50)
private let bootedAfter = date(150)

private func reopen(
    _ directory: URL, bootedAt: Date? = bootedBefore, resumes: Bool = true, at now: Date = date(200),
    hook: OpeningHook = { _, _ in }
) throws -> Journal {
    try Journal(
        directory: directory, engineBuild: "2", systemBootedAt: bootedAt, resumesInterruptedTransfers: resumes,
        now: { now }, openingHook: hook)
}

private func newJob(
    _ state: JobState = .running, sources: [String] = ["a"], pauseReason: JobPauseReason? = nil,
    isListed: Bool = false, finishedAt: Date? = nil, failure: ExpansionFailure? = nil
) throws -> TransferJob {
    let spec = JobSpec(
        operation: .copy(
            sources: try sources.map { SourceRef(location: try .at($0)) }, destinationDirectory: try .at("to")))
    let none = JobCounters(
        expansionComplete: isListed, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
        bytesDone: 0, pendingDecisions: 0)
    return TransferJob(
        journalled: Job(
            id: JobID(), spec: spec, priorityClass: .user, queuePosition: 1, groupID: nil, state: state,
            pauseReason: pauseReason, counters: none, createdAt: date(0), startedAt: nil, finishedAt: finishedAt,
            summary: nil),
        rememberedChoices: [:], expansionFailure: failure)
}

private func newItem(
    _ id: JobItemID, of job: TransferJob, _ name: String = "a", _ state: JobItem.State = .pending,
    kind: JobItem.Kind = .file, in parent: JobItemID? = nil, on destination: FileSystemID = .local,
    tempName: FileName? = nil, step: TransferItem.Step = .none, moves: Bool = false
) throws -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: job.job.id, kind: kind, action: .copy, source: try .at(name),
            destination: try .at("to/\(name)", on: destination), size: 10, bytesDone: 4, state: state, lastError: nil,
            conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
            warnings: [], previousAttributes: nil),
        parentItemID: parent, tempName: tempName, step: step, removeSourceAfter: moves)
}

private func recount(_ items: [TransferItem], isListed: Bool) -> JobCounters {
    func count(_ state: JobItem.State) -> Int { items.count { $0.item.state == state } }
    return JobCounters(
        expansionComplete: isListed, itemsTotal: items.count, itemsDone: count(.done), itemsFailed: count(.failed),
        itemsSkipped: count(.skipped), bytesTotal: items.reduce(0) { $0 + $1.item.size },
        bytesDone: items.reduce(0) { $0 + $1.item.bytesDone }, pendingDecisions: count(.needsDecision))
}

/// What the opening of a journal does with what an earlier engine left (transfers.md sections 14.1 to 14.3).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RecoveryJournal: SchedulerFixtures {
    // MARK: Earlier versions

    /// Leaves a journal of version 1 or 2 that was shut down in order: a job that has listed only one of its two
    /// sources, a paused one that has listed all, and one that is still listing. Version 2 also has what it added.
    private func makeJournal(
        ofVersion version: Int, in directory: URL
    ) throws -> (jobs: [TransferJob], items: [TransferItem]) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try observer(directory)
        defer { database.close() }
        try database.execute("PRAGMA journal_mode = WAL")
        try database.execute(version == 1 ? version1 : version2)
        try database.execute("INSERT INTO meta VALUES (\(version), 'old', 1, 100.0)")
        let encoder = JSONEncoder()
        func blob(_ value: (some Encodable)?) throws -> Database.Value {
            try value.map { .blob(try encoder.encode($0)) } ?? .null
        }
        var jobs = [
            try newJob(.failed, sources: ["a", "b"], isListed: true, finishedAt: date(9)),
            try newJob(.paused, pauseReason: .destinationFull, isListed: true),
            try newJob(.queued, sources: ["a", "b"]),
        ]
        var items: [TransferItem] = []
        for index in jobs.indices {
            jobs[index].setQueuePosition(index)
            jobs[index].rememberedChoices = [.fileExists: .keepBoth]
            var item = try newItem(
                Int64(index + 1), of: jobs[index], "a", index == 0 ? .failed : .pending,
                on: far, tempName: .part, step: .replacing)
            item.attempts = 3
            item.sourceSnapshot = Snapshot(size: 10, modified: nil, etag: "e")
            if version == 2 {
                // It had started an upload, of which it did not record the id.
                item.isDirectPartial = true
                item.wasInterrupted = true
                item.distrustsPartialData = true
                jobs[index].expansionFailure = ExpansionFailure(error: .notFound(.root), isOnItem: true)
            }
            jobs[index].add(item)
            items.append(item)
        }
        func insert(into table: String, _ values: [Database.Value], added: [Database.Value]) throws {
            let values = version == 1 ? values : values + added
            let marks = Array(repeating: "?", count: values.count).joined(separator: ", ")
            try database.run("INSERT INTO \(table) VALUES (\(marks))", values)
        }
        for job in jobs {
            let counters = job.job.counters
            try insert(
                into: "jobs",
                [
                    .init(job.job.id), .text("user"), .init(job.job.queuePosition), .null,
                    .text(job.job.state.rawValue), job.job.pauseReason.map { .text($0.rawValue) } ?? .null,
                    .init(counters.expansionComplete), .init(counters.itemsTotal), .init(counters.itemsDone),
                    .init(counters.itemsFailed), .init(counters.itemsSkipped), .init(counters.bytesTotal),
                    .init(counters.bytesDone), .init(counters.pendingDecisions), try blob(job.rememberedChoices),
                    .null, .init(job.job.createdAt), .null, job.job.finishedAt.map { .init($0) } ?? .null,
                ], added: [try blob(job.expansionFailure)])
            try database.run("INSERT INTO job_specs VALUES (?, ?)", [.init(job.job.id), try blob(job.job.spec)])
        }
        for entry in items {
            let item = entry.item
            try insert(
                into: "items",
                [
                    .integer(item.id), .init(item.jobID), .null, .text("file"), .text("copy"), try blob(item.source),
                    try blob(item.destination), try blob(entry.tempName), try blob(entry.sourceSnapshot),
                    .init(item.size), .init(item.bytesDone), .text(item.state.rawValue), .text("replacing"),
                    .init(entry.attempts), .init(false), .null, .null, .null, .init(false),
                    try blob(item.verification), try blob(item.warnings), .null, .null, .init(entry.isDirectPartial),
                    .real(7),
                ], added: [.init(entry.wasInterrupted), .init(entry.distrustsPartialData)])
        }
        try database.run(
            "INSERT INTO pending_dirs VALUES (3, ?, ?, 0)", [.init(jobs[2].job.id), try blob(items[2].item.source)])
        return (jobs, items)
    }

    @Test(arguments: [1, 2])
    func aJournalOfAnEarlierVersionKeepsEveryValue(version: Int) throws {
        try withDirectory { directory in
            var (jobs, items) = try makeJournal(ofVersion: version, in: directory)
            let old = try dump(directory)

            let journal = try reopen(directory)

            #expect(journal.previousRun?.openedAt == before)
            #expect(journal.previousRun?.endedCleanly == true)
            // Version 1 did not record that the lister had given up.
            if version == 1 {
                jobs[0].expansionFailure = ExpansionFailure(error: .sourcesNotListed, isOnItem: false)
            }
            #expect(try journal.jobs() == jobs)
            #expect(try jobs.flatMap { try journal.items(of: $0.job.id) } == items)
            #expect(items.allSatisfy { $0.uploadID == nil })
            #expect(try journal.pendingDirectories(of: jobs[2].job.id).map(\.itemID) == [3])
            #expect(journal.makeItemID() == 4)
            let new = try dump(directory)
            #expect(new[1] == [[.integer(3), .text("2"), .integer(0), .real(200)]])
            for table in 2..<old.count {
                #expect(new[table].count == old[table].count)
                for (row, was) in zip(new[table], old[table]) {
                    #expect(Array(row.prefix(was.count)) == was)
                    // What is new in an item says nothing.
                    if table == 4 { #expect(row.dropFirst(was.count).allSatisfy { $0 == .null || $0 == .integer(0) }) }
                }
            }

            // It is written as one of this version.
            items[1].wasInterrupted = true
            items[1].distrustsPartialData = true
            items[1].isDirectPartial = true
            items[1].uploadID = "upload"
            try journal.save(jobs[1], items: [items[1]])
            journal.close()
            #expect(try reopen(directory).items(of: jobs[1].job.id) == [items[1]])
        }
    }

    @Test func aNewJournalHasTheTablesOfAMigratedOne() throws {
        func columns(_ directory: URL) throws -> [Set<String>] {
            let database = try observer(directory)
            defer { database.close() }
            return try ["jobs", "items"].map { table in
                Set(
                    try database.run("SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('\(table)')")
                        .map { "\($0)" })
            }
        }
        for version in [1, 2] {
            try withDirectory { migrated in
                _ = try makeJournal(ofVersion: version, in: migrated)
                try reopen(migrated).close()
                try withDirectory { new in
                    try reopen(new).close()
                    #expect(try columns(new) == columns(migrated))
                }
            }
        }
    }

    // MARK: What was running

    @Test(arguments: [true, false], [true, false])
    func whatWasRunningIsPendingAndMarked(endsCleanly: Bool, resumes: Bool) throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: before)
            var items: [JobID: [TransferItem]] = [:]
            var expected: [TransferJob] = []
            for (state, reason) in JobState.allCases.map({ ($0, $0 == .paused ? .user : nil) })
                + [(.paused, JobPauseReason.destinationFull)] as [(JobState, JobPauseReason?)]
            {
                var job = try newJob(
                    state, pauseReason: reason, isListed: true, finishedAt: state.isTerminal ? date(1) : nil)
                job.setQueuePosition(expected.count)
                let own = try JobItem.State.allCases.map { try newItem(journal.makeItemID(), of: job, "a", $0) }
                for item in own { job.add(item) }
                try journal.add(job, items: own)
                items[job.job.id] = own
                expected.append(job)
            }
            if endsCleanly { try journal.markCleanShutdown() }
            journal.close()

            let reopened = try reopen(directory, resumes: resumes)

            for (job, was) in zip(try reopened.jobs(), expected) {
                let isTakenOver = was.job.state == .running || was.job.state == .waitingForConnection
                #expect(job.job.state == (!isTakenOver ? was.job.state : resumes ? .queued : .paused))
                #expect(
                    job.job.pauseReason == (!isTakenOver ? was.job.pauseReason : resumes ? nil : .restoredPaused))
                #expect(job.job.counters == was.job.counters)
                let now = try reopened.items(of: job.job.id)
                #expect(job.job.counters == recount(now, isListed: true))
                for (item, was) in zip(now, try #require(items[job.job.id])) {
                    switch was.item.state {
                    case .running, .verifying, .retryWait, .paused, .waitingForConnection:
                        #expect(item.item.state == .pending && item.wasInterrupted, "\(was.item.state)")
                    case .pending, .needsDecision, .awaitingChildren, .done, .skipped, .failed, .cancelled:
                        #expect(item == was)
                    }
                }
            }
        }
    }

    // MARK: Data that is not trusted

    private enum End: CaseIterable { case clean, killed, restarted, unknownBoot }

    private struct Left {
        var state = JobItem.State.pending
        var isRemote = false
        var tempName: FileName?
        var step = TransferItem.Step.none
        /// After an end without order, on a Mac that was not restarted.
        var isMarked = false
    }

    private static let left: [Left] =
        JobItem.State.allCases.flatMap { state in
            [
                Left(state: state),
                Left(state: state, tempName: .part),
                Left(state: state, isRemote: true),
                Left(
                    state: state, isRemote: true, tempName: .part,
                    isMarked: ![.done, .skipped, .cancelled].contains(state)),
            ]
        }
        + [TransferItem.Step.replacing, .published, .copied, .renamedToTemp].map {
            Left(state: .running, isRemote: true, tempName: .part, step: $0)
        }
        + [false, true].map { Left(state: .running, isRemote: $0, step: .continuing, isMarked: $0) }
        + [Left(state: .cancelled, tempName: .part, step: .replacing)]

    @Test(arguments: End.allCases)
    private func dataIsNotTrustedAfterAnEndWithoutOrder(_ end: End) throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: before)
            var job = try newJob(.paused, pauseReason: .user)
            let items = try Self.left.map {
                try newItem(
                    journal.makeItemID(), of: job, "a", $0.state, on: $0.isRemote ? far : .local,
                    tempName: $0.tempName, step: $0.step)
            }
            for item in items { job.add(item) }
            try journal.add(job, items: items)
            if end == .clean { try journal.markCleanShutdown() }
            journal.close()

            let bootedAt: Date? =
                switch end {
                case .clean, .restarted: bootedAfter
                case .killed: bootedBefore
                case .unknownBoot: nil
                }
            let reopened = try reopen(directory, bootedAt: bootedAt)
            let marks = try reopened.items(of: job.job.id).map(\.distrustsPartialData)
            #expect(
                marks
                    == Self.left.map {
                        switch end {
                        case .clean: false
                        case .killed: $0.isMarked
                        case .restarted, .unknownBoot:
                            ![.done, .skipped, .cancelled].contains($0.state) || $0.step == .replacing
                        }
                    })
        }
    }

    /// Note (1) of `M2-T10`: the opening after the power loss is the only one that knows of it.
    @Test func theMarkSurvivesAnOrderlyQuit() throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: before)
            var job = try newJob(.paused, pauseReason: .user)
            let item = try newItem(journal.makeItemID(), of: job, "a", .paused, tempName: .part)
            job.add(item)
            try journal.add(job, items: [item])
            journal.close()

            let second = try reopen(directory, bootedAt: bootedAfter)
            try second.markCleanShutdown()
            second.close()
            let third = try reopen(directory, bootedAt: bootedAfter, at: date(300))
            #expect(third.previousRun?.endedCleanly == true)
            let kept = try #require(try third.item(item.item.id))
            #expect(kept.distrustsPartialData && kept.wasInterrupted)

            // Until the item gives up what is there.
            var forgetful = kept
            forgetful.forgetPartialData()
            #expect(!forgetful.distrustsPartialData && forgetful.wasInterrupted)
            var details = ItemDetails(kept)
            #expect(details.distrustsPartialData)
            details.distrustsPartialData = false
            forgetful = kept
            forgetful.apply(details)
            #expect(!forgetful.distrustsPartialData && forgetful.wasInterrupted)
        }
    }

    @Test(arguments: [OpeningStage.migrated, .marked], [1, 2, 3])
    func anOpeningThatIsRefusedChangesNothing(at refused: OpeningStage, version: Int) throws {
        try withDirectory { directory in
            if version < 3 {
                _ = try makeJournal(ofVersion: version, in: directory)
            } else {
                let journal = try reopen(directory, at: before)
                var job = try newJob()
                let item = try newItem(journal.makeItemID(), of: job, "a", .running, tempName: .part)
                job.add(item)
                try journal.add(job, items: [item])
                journal.close()
            }
            let database = try observer(directory)
            try database.execute("UPDATE meta SET clean_shutdown = 0; UPDATE items SET state = 'running'")
            database.close()
            let old = try dump(directory)

            var stages: [OpeningStage] = []
            #expect(throws: Refused.self) {
                try reopen(directory, bootedAt: bootedAfter) { stage, _ in
                    stages.append(stage)
                    if stage == refused { throw Refused() }
                }
            }
            #expect(stages.last == refused)
            #expect(try dump(directory) == old)

            let next = try reopen(directory, bootedAt: bootedAfter)
            #expect(next.previousRun?.openedAt == before)
            #expect(next.previousRun?.endedCleanly == false)
            let items = try next.jobs().flatMap { try next.items(of: $0.job.id) }
            #expect(!items.isEmpty)
            #expect(items.allSatisfy { $0.wasInterrupted && $0.distrustsPartialData })
        }
    }

    // MARK: Set aside

    private enum Damage: CaseIterable {
        case garbage, truncated, truncatedWithLog, logAlone, failedCheck, newerSchema, unreadable
    }

    private func replace(_ directory: URL) throws -> (journal: Journal, setAside: URL?) {
        try Journal.openOrReplace(
            directory: directory, engineBuild: "2", systemBootedAt: bootedBefore, resumesInterruptedTransfers: true,
            now: { date(200) })
    }

    @Test(arguments: Damage.allCases)
    private func aDamagedJournalIsSetAsideAsItIs(_ damage: Damage) throws {
        try withDirectory { directory in
            var journal: Journal? = try reopen(directory, at: before)
            let job = try newJob()
            try journal?.add(
                job, items: try (0..<200).map { try newItem(try #require(journal).makeItemID(), of: job, "\($0)") })
            /// As a crash leaves it: with a log that is not in the file yet.
            func crash() throws {
                let (file, log) = (try Data(contentsOf: directory.journal), try Data(contentsOf: directory.journalLog))
                #expect(!log.isEmpty)
                journal?.close()
                try file.write(to: directory.journal)
                try log.write(to: directory.journalLog)
            }
            switch damage {
            case .garbage:
                journal?.close()
                try Data(repeating: 0x5A, count: 10_000).write(to: directory.journal)
            case .truncated:
                journal?.close()
                let whole = try Data(contentsOf: directory.journal)
                try whole.prefix(whole.count / 2).write(to: directory.journal)
            case .truncatedWithLog:
                try crash()
                try Data(contentsOf: directory.journal).prefix(50).write(to: directory.journal)
                // The first page is not in it.
                let log = try Data(contentsOf: directory.journalLog)
                try log.prefix(32).write(to: directory.journalLog)
            case .logAlone:
                try crash()
                try FileManager.default.removeItem(at: directory.journal)
            case .failedCheck:
                journal?.close()
                // The page of the specs is lost, which the opening does not read otherwise.
                let observer = try observer(directory)
                let place = try observer.run(
                    "SELECT (rootpage - 1) * page_size, page_size FROM sqlite_schema, pragma_page_size WHERE name = 'job_specs'"
                )
                observer.close()
                guard case .integer(let start)? = place.first?[0], case .integer(let size)? = place.first?[1] else {
                    Issue.record("no page")
                    return
                }
                var whole = try Data(contentsOf: directory.journal)
                whole.replaceSubrange(Int(start)..<Int(start + size), with: Data(count: Int(size)))
                try whole.write(to: directory.journal)
            case .newerSchema, .unreadable:
                let observer = try observer(directory)
                try observer.execute(
                    damage == .newerSchema
                        ? "UPDATE meta SET schema_version = 4"
                        : "UPDATE items SET destination = x'00', temp_name = x'00', state = 'running'")
                if damage == .unreadable {
                    // Only a row that can have been written in part is read.
                    try observer.execute("UPDATE items SET step = 'none'")
                }
                observer.close()
                try crash()
            }
            journal = nil
            let file = try? Data(contentsOf: directory.journal)
            let log = try? Data(contentsOf: directory.journalLog)
            // Names that are taken: of a journal, and of a log alone.
            let taken = ["journal-corrupt-20010101T000320Z.sqlite", "journal-corrupt-20010101T000320Z-2.sqlite-wal"]
            for name in taken { try Data("mine".utf8).write(to: directory.appendingPathComponent(name)) }

            let (new, setAside) = try replace(directory)

            let name = "journal-corrupt-20010101T000320Z-3.sqlite"
            #expect(setAside?.lastPathComponent == (file == nil ? name + "-wal" : name))
            #expect((try? Data(contentsOf: directory.appendingPathComponent(name))) == file)
            let keptLog = try? Data(contentsOf: directory.appendingPathComponent(name + "-wal"))
            // Where there was none, the SQLite of Linux leaves one without content.
            #expect(keptLog == log || log == nil && keptLog == Data())
            for name in taken {
                #expect(try Data(contentsOf: directory.appendingPathComponent(name)) == Data("mine".utf8))
            }
            #expect(new.previousRun == nil)
            #expect(try new.jobs().isEmpty)
            try new.add(job)
            new.close()
            #expect(try replace(directory).setAside == nil)
            #expect(try reopen(directory).jobs().map(\.job.id) == [job.job.id])
        }
    }

    /// It is left alone if the engine is lost while it sets a journal aside.
    @Test func anEmptyLogAloneIsNoJournal() throws {
        try withDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.journalLog)
            let (journal, setAside) = try replace(directory)
            #expect(setAside == nil)
            #expect(journal.previousRun == nil)
            let job = try newJob(.queued)
            try journal.add(job)
            journal.close()
            #expect(try reopen(directory).jobs() == [job])
        }
    }

    @Test func aGoodJournalStays() throws {
        try withDirectory { directory in
            let (journal, setAside) = try replace(directory)
            #expect(setAside == nil)
            let job = try newJob(.queued)
            try journal.add(job)
            journal.close()
            let again = try replace(directory)
            #expect(again.setAside == nil)
            #expect(try again.journal.jobs() == [job])
        }
    }

    private enum Obstacle: CaseIterable { case busy, full }

    /// The file can be good, so it keeps its place and its content.
    @Test(arguments: Obstacle.allCases)
    private func aJournalThatCannotBeOpenedNowStays(_ obstacle: Obstacle) throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: before)
            let job = try newJob(.queued)
            try journal.add(job)
            journal.close()
            let old = try dump(directory)

            let holder = try observer(directory)
            if obstacle == .busy { try holder.execute("BEGIN IMMEDIATE") }
            let error = #expect(throws: DatabaseError.self) {
                try Journal.openOrReplace(
                    directory: directory, engineBuild: String(repeating: "x", count: 500_000),
                    systemBootedAt: bootedBefore, resumesInterruptedTransfers: true, now: { date(200) },
                    openingHook: { stage, database in
                        guard stage == .connected else { return }
                        try database.execute("PRAGMA busy_timeout = 10")
                        if obstacle == .full { try database.execute("PRAGMA max_page_count = 1") }
                    })
            }
            #expect(error.map { $0.code & 0xFF } == (obstacle == .busy ? 5 : 13))
            if obstacle == .busy { try holder.execute("ROLLBACK") }
            holder.close()
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy {
                    !$0.contains("corrupt")
                })
            #expect(try dump(directory) == old)
            #expect(try reopen(directory).jobs() == [job])
        }
    }

    @Test func theAppIsToldWithoutTheTextOfTheError() {
        for (error, expected) in [
            (DatabaseError(code: 13), .insufficientSpace), (DatabaseError(code: 13 | 1 << 8), .insufficientSpace),
            (DatabaseError(code: 8 | 3 << 8), .readOnly), (CocoaError(.fileWriteOutOfSpace), .insufficientSpace),
            (DatabaseError(code: 5), .other(domain: "SQLite", code: 5, message: "")),
            (VFSError.quotaExceeded, .quotaExceeded),
            (
                JournalError.unreadable(column: "spec"),
                .other(domain: "TransferEngine.JournalError", code: 0, message: "")
            ),
        ] as [(any Error, VFSError)] {
            #expect(Journal.problem(for: error) == expected)
        }
    }

    // MARK: Closing

    @Test func aClosedJournalThrowsAndLetsAnotherOneOpen() throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: before)
            var job = try newJob(.queued)
            let item = try newItem(journal.makeItemID(), of: job)
            job.add(item)
            try journal.add(job, items: [item])
            journal.close()
            journal.close()
            let id = job.job.id
            let calls: [(String, () throws -> Void)] = [
                ("markCleanShutdown", { try journal.markCleanShutdown() }),
                ("add", { try journal.add(newJob()) }),
                ("reposition", { try journal.reposition([job]) }),
                ("save", { try journal.save(job, items: [item]) }),
                ("forgetPartialData", { try journal.forgetPartialData(of: [item.item.id]) }),
                ("removeOldItems", { try journal.removeOldItems() }),
                ("jobsOverLimit", { _ = try journal.jobsOverLimit() }),
                ("remove", { try journal.remove([id]) }),
                ("jobs", { _ = try journal.jobs() }),
                ("job", { _ = try journal.job(id) }),
                ("contains", { _ = try journal.contains(id) }),
                ("lastQueuePosition", { _ = try journal.lastQueuePosition() }),
                ("items", { _ = try journal.items(of: id) }),
                ("items in", { _ = try journal.items(of: id, in: [.pending]) }),
                ("itemsWithPartialData", { _ = try journal.itemsWithPartialData() }),
                ("itemsOfSummary", { _ = try journal.itemsOfSummary(of: id) }),
                ("parentsOfUnfinished", { _ = try journal.parentsOfUnfinished(of: id) }),
                ("item", { _ = try journal.item(item.item.id) }),
                ("destinationNames", { _ = try journal.destinationNames(in: nil, of: id, after: 0, limit: 1) }),
                ("pendingDirectories", { _ = try journal.pendingDirectories(of: id) }),
                ("topLevelItemCount", { _ = try journal.topLevelItemCount(of: id) }),
                ("topLevelSources", { _ = try journal.topLevelSources(of: id) }),
                ("childNames", { _ = try journal.childNames(of: item.item.id) }),
            ]
            func allThrow() {
                for (name, call) in calls { #expect(throws: DatabaseError.self, "\(name)") { try call() } }
            }
            allThrow()
            // It has let go of the file, and does nothing to that of the next one.
            let next = try reopen(directory) { stage, database in
                if stage == .connected { try database.execute("PRAGMA busy_timeout = 0") }
            }
            allThrow()
            #expect(try next.jobs() == [job])
            #expect(try next.items(of: id) == [item])
        }
    }

    // MARK: Retention

    @Test func whatRetryNeedsIsKept() throws {
        try withDirectory { directory in
            let journal = try reopen(directory, at: date(30 * day))
            func record(_ job: TransferJob, _ items: [TransferItem]) throws -> TransferJob {
                var job = job
                for item in items { job.add(item) }
                try journal.add(job, items: items)
                return job
            }
            func kept(_ job: TransferJob) throws -> [String] { try journal.items(of: job.job.id).map(\.name) }

            var job = try newJob(
                .completedWithErrors, sources: ["file", "failed", "folder"], isListed: true, finishedAt: date(1))
            let top = [
                try newItem(journal.makeItemID(), of: job, "file", .done),
                try newItem(journal.makeItemID(), of: job, "failed", .failed, kind: .directory),
                try newItem(journal.makeItemID(), of: job, "folder", .done, kind: .directory),
            ]
            let children = [
                try newItem(journal.makeItemID(), of: job, "failed/done", .done, in: top[1].item.id),
                try newItem(
                    journal.makeItemID(), of: job, "failed/below", .done, kind: .directory, in: top[1].item.id),
                try newItem(
                    journal.makeItemID(), of: job, "folder/below", .done, kind: .directory, in: top[2].item.id),
            ]
            let last = [
                try newItem(journal.makeItemID(), of: job, "failed/below/gone", .done, in: children[1].item.id),
                try newItem(journal.makeItemID(), of: job, "folder/below/bad", .failed, in: children[2].item.id),
                try newItem(journal.makeItemID(), of: job, "folder/below/gone", .done, in: children[2].item.id),
                // Only of a move does it keep the folder.
                try newItem(journal.makeItemID(), of: job, "folder/below/gone", .skipped, in: children[2].item.id),
            ]
            job = try record(job, top + children + last)

            // The lister gave up, and nothing has failed.
            var unlisted = try newJob(
                .completedWithErrors, sources: ["one", "two"], isListed: true, finishedAt: date(1),
                failure: ExpansionFailure(error: .timedOut, isOnItem: false))
            unlisted = try record(unlisted, [try newItem(journal.makeItemID(), of: unlisted, "one", .done)])

            var move = try newJob(.completedWithErrors, isListed: true, finishedAt: date(1))
            let moved = try newItem(journal.makeItemID(), of: move, "a", .failed, kind: .directory, moves: true)
            let inner = try newItem(
                journal.makeItemID(), of: move, "a/b", .done, kind: .directory, in: moved.item.id, moves: true)
            let skipped = try newItem(
                journal.makeItemID(), of: move, "a/b/skipped", .skipped, in: inner.item.id, moves: true)
            move = try record(move, [moved, inner, skipped])

            var ended: [TransferJob] = []
            for state in [JobState.completed, .cancelled] {
                let job = try newJob(state, isListed: true, finishedAt: date(1))
                ended.append(try record(job, [try newItem(journal.makeItemID(), of: job, "a", .done)]))
            }
            let recent = try newJob(.completed, isListed: true, finishedAt: date(29 * day))
            _ = try record(recent, [try newItem(journal.makeItemID(), of: recent, "a", .done)])

            // Again it finds nothing more.
            for _ in 0..<2 {
                try journal.removeOldItems()

                #expect(try kept(job) == ["file", "failed", "folder", "done", "below", "below", "bad"])
                #expect(try kept(unlisted) == ["one"])
                #expect(try kept(move) == ["a", "b", "skipped"])
                for job in ended { #expect(try kept(job).isEmpty) }
                #expect(try kept(recent) == ["a"])
                // What the lister asks before it makes an item.
                #expect(try journal.topLevelSources(of: job.job.id).map(\.source) == top.map(\.item.source))
                #expect(try journal.topLevelItemCount(of: job.job.id) == 3)
                #expect(try journal.topLevelSources(of: unlisted.job.id).map(\.name?.display) == ["one"])
                #expect(try Set(journal.childNames(of: top[1].item.id).map(\.display)) == ["done", "below"])
                #expect(try journal.jobs().first { $0.job.id == unlisted.job.id } == unlisted)
            }
        }
    }

    /// With the queue itself: the folder failed when it was finished, so it is listed again.
    @Test func retryAfterRetentionMakesNothingTwice() async throws {
        let mayFinish = Watched(false)
        let performer = FakePerformer { work in
            if work.phase == .finish, work.item.name == "folder", !mayFinish.value { throw VFSError.readOnly }
        }
        let source = try await memory([
            TreeNode("folder", .directory([small("x"), TreeNode("below", .directory([small("y")]))])), small("z"),
        ])
        try await withJournalDirectory { directory in
            var job = JobID()
            try await withQueue(
                sessions: FakeSessions([source]), performer: performer, directory: directory
            ) { test in
                job = try await test.queue.submit(copy("folder", "z"))
                #expect(try await test.end(of: job).state == .completedWithErrors)
                #expect(await test.queue.wait { $0.isEmpty })
            }
            let journal = try reopen(directory, at: Date())
            try journal.removeOldItems()
            #expect(try journal.items(of: job).map(\.name).sorted() == ["below", "folder", "x", "z"])
            journal.close()

            mayFinish.update { $0 = true }
            let performed = performer.now.starts.count
            try await withQueue(
                sessions: FakeSessions([source]), performer: performer, directory: directory
            ) { test in
                try await test.queue.retryFailed(job)
                #expect(try await test.end(of: job).state == .completed)
                #expect(try await test.queue.items(of: job).map(\.name).sorted() == ["below", "folder", "x", "z"])
            }
            #expect(performer.now.starts.dropFirst(performed).map(\.name) == ["folder", "folder"])
        }
    }
}
