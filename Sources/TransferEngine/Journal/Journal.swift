import Dispatch
import EngineProtocol
import Foundation
import Synchronization
import VFS

package enum JournalError: Error, Equatable {
    /// Written by another version of the engine. The file is left as it was.
    case unknownSchema(version: Int64)
    /// The job was never added, or retention has removed it.
    case unknownJob(JobID)
    /// A stored value is not what this column holds.
    case unreadable(column: String)
}

/// How far the opening of a journal has come.
package enum OpeningStage: Sendable {
    /// Nothing was checked or written yet.
    case connected
    /// Inside the transaction of the opening, like `marked`.
    case migrated
    case marked
}

/// If it throws, the opening does too, and has changed nothing.
package typealias OpeningHook = (OpeningStage, Database) throws -> Void

/// A directory that expansion has discovered but not listed yet (transfers.md section 3, step 4).
package struct PendingDirectory: Sendable, Equatable {
    package var itemID: JobItemID
    package var source: Location
    package var depth: Int

    package init(itemID: JobItemID, source: Location, depth: Int) {
        self.itemID = itemID
        self.source = source
        self.depth = depth
    }
}

/// The record of jobs and items that survives a crash (transfers.md section 14).
///
/// When a call returns, its change is in the file; only then may the caller act on it. If it throws, nothing was
/// written. Owned by one actor, so it is not `Sendable`.
package final class Journal {
    /// How the engine that used this journal before ended.
    package struct PreviousRun {
        package var openedAt: Date
        package var endedCleanly: Bool
    }

    package static let fileName = "journal.sqlite"
    private static let keptTerminalJobs = 1000
    private static let keptItemRows: TimeInterval = 7 * 24 * 60 * 60

    /// `nil` for a new journal.
    package private(set) var previousRun: PreviousRun?
    /// Called after each write, before the call that made it returns. For tests.
    package var afterWrite: () -> Void = {}
    /// Called before each write; if it throws, nothing is written. For tests.
    package var beforeWrite: () throws -> Void = {}
    /// The queue has halted: every later write throws this, and nothing is written.
    package var refusal: (any Error)?

    private let database: Database
    private let now: () -> Date
    private var lastItemID: JobItemID = 0
    /// Up to when the jobs have ended whose old items are gone already.
    private var itemsRemovedUpTo = Date.distantPast
    private let encoder = JSONEncoder()

    /// Opens the journal in `directory`, or creates both. What an earlier engine left running becomes pending, and what
    /// it may not have stored is marked (transfers.md section 14.3). If it throws, nothing of that was written, and the
    /// next opening finds the same.
    ///
    /// Without `systemBootedAt` the Mac counts as restarted since. Without `resumesInterruptedTransfers` the jobs that
    /// were running are paused. `openingHook` is for tests.
    package init(
        directory: URL, engineBuild: String, systemBootedAt: Date? = nil, resumesInterruptedTransfers: Bool = true,
        now: @escaping () -> Date = { Date() }, openingHook: OpeningHook = { _, _ in }
    ) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let file = directory.appendingPathComponent(Self.fileName)
        // SQLite would delete a log whose database is gone.
        if Self.size(of: file) == 0, Self.size(of: Self.log(of: file)) > 0 { throw DatabaseError.corrupt }

        database = try Database(path: file.path)
        self.now = now
        do {
            try openingHook(.connected, database)
            try database.checkIntegrity()
            try database.execute("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON")
            // Only this write waits for the disk. If a power loss undid it, the journal would say that the engine had
            // shut down in order, and partial files that never reached the disk would be resumed.
            try database.execute("PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
            previousRun = try database.transaction {
                try open(engineBuild, systemBootedAt, resumesInterruptedTransfers, openingHook)
            }
            try database.execute("PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF")
        } catch {
            database.close(keepsLog: Self.meansDamage(error))
            throw error
        }
    }

    /// Opens the journal in `directory`. One that is damaged, or that a newer engine has written, gets another name,
    /// `setAside`, and an empty one takes its place. Any other error is thrown, because the file may be good.
    /// `onSetAside` gets the new name before the empty one is made, which can fail.
    package static func openOrReplace(
        directory: URL, engineBuild: String, systemBootedAt: Date?, resumesInterruptedTransfers: Bool,
        now: @escaping () -> Date, onSetAside: (URL) -> Void = { _ in }, openingHook: OpeningHook = { _, _ in }
    ) throws -> (journal: Journal, setAside: URL?) {
        func open() throws -> Journal {
            try Journal(
                directory: directory, engineBuild: engineBuild, systemBootedAt: systemBootedAt,
                resumesInterruptedTransfers: resumesInterruptedTransfers, now: now, openingHook: openingHook)
        }
        do {
            return (try open(), nil)
        } catch let error where meansDamage(error) {
            let setAside = try setAside(in: directory, at: now())
            onSetAside(setAside)
            return (try open(), setAside)
        }
    }

    /// Every later call throws and touches no file. May be called twice.
    package func close() { database.close() }

    /// What the app is told of an error of the journal.
    package static func problem(for error: any Error) -> VFSError {
        switch error {
        case let error as DatabaseError where error.meansDiskFull: .insufficientSpace
        case let error as DatabaseError where error.meansReadOnly: .readOnly
        case let error as DatabaseError: .other(domain: "SQLite", code: Int(error.code), message: "")
        case let error as CocoaError where error.code == .fileWriteOutOfSpace: .insufficientSpace
        case let error as CocoaError where error.code == .fileWriteVolumeReadOnly: .readOnly
        default: VFSError(recording: error)
        }
    }

    // MARK: Opening

    /// Inside one transaction.
    private func open(
        _ engineBuild: String, _ systemBootedAt: Date?, _ resumesInterruptedTransfers: Bool, _ hook: OpeningHook
    ) throws -> PreviousRun? {
        let openedAt = Value(now())
        try database.execute(Self.metaSchema)
        var previous: PreviousRun?
        if let meta = try database.run("SELECT schema_version, last_opened_at, clean_shutdown FROM meta").first {
            guard case .integer(let version) = meta[0] else { throw JournalError.unreadable(column: "schema_version") }
            guard case .real(let seconds) = meta[1] else { throw JournalError.unreadable(column: "last_opened_at") }
            guard 1...Self.schemaVersion ~= version else { throw JournalError.unknownSchema(version: version) }
            if version < 2 { try migrateFromVersion1() }
            if version < 3 { try database.execute(Self.migrationFromVersion2) }
            if version < 4 { try database.execute(Self.migrationFromVersion3) }
            previous = PreviousRun(
                openedAt: Date(timeIntervalSinceReferenceDate: seconds), endedCleanly: meta[2] == .integer(1))
        } else {
            try database.execute(Self.schema)
            try database.run(
                "INSERT INTO meta (schema_version, engine_build, clean_shutdown, last_opened_at) VALUES (?, ?, 0, ?)",
                [.integer(Self.schemaVersion), .text(engineBuild), openedAt])
        }
        try hook(.migrated, database)

        if let previous {
            try takeOver(resumesInterruptedTransfers)
            if !previous.endedCleanly {
                let hasRestarted = systemBootedAt.map { $0 > previous.openedAt } ?? true
                try markPartialData(hasRestarted: hasRestarted)
            }
        }
        try hook(.marked, database)

        try database.run(
            "UPDATE meta SET schema_version = ?, engine_build = ?, clean_shutdown = 0, last_opened_at = ?",
            [.integer(Self.schemaVersion), .text(engineBuild), openedAt])
        // Kept by SQLite also when the rows are gone, so an id is never used twice.
        if case .integer(let id)? = try database.run("SELECT seq FROM sqlite_sequence WHERE name = 'items'").first?[0] {
            lastItemID = id
        }
        return previous
    }

    private func migrateFromVersion1() throws {
        try database.execute(Self.migrationFromVersion1)
        // Version 1 did not record that the lister had given up. Without this such a job could end as completed.
        let failure = try encode(ExpansionFailure(error: .sourcesNotListed, isOnItem: false))
        let listed = try select(
            ["id", "spec"], "FROM jobs JOIN job_specs ON job_id = id WHERE expansion_complete <> 0"
        ) { row -> (id: JobID, spec: JobSpec) in (try row.uuid("id"), try row.decoded("spec")) }
        for job in listed where try topLevelItemCount(of: job.id) < Expansion.sourceCount(of: job.spec.operation) {
            try database.run("UPDATE jobs SET expansion_failure = ? WHERE id = ?", [failure, Value(job.id)])
        }
    }

    /// Nothing runs any more, also after an orderly end. No counter counts one of these states of an item.
    private func takeOver(_ resumesInterruptedTransfers: Bool) throws {
        let interrupted: [JobItem.State] = [.running, .verifying, .retryWait, .paused, .waitingForConnection]
        try database.run(
            """
            UPDATE items SET state = '\(JobItem.State.pending.rawValue)', was_interrupted = 1
            WHERE job_id IN (SELECT id FROM jobs) AND state IN (\(Self.list(interrupted)))
            """)
        let state = resumesInterruptedTransfers ? JobState.queued : .paused
        let reason = resumesInterruptedTransfers ? nil : JobPauseReason.restoredPaused
        try database.run(
            "UPDATE jobs SET state = ?, pause_reason = ? WHERE state IN (\(Self.list([JobState.running, .waitingForConnection])))",
            [.text(state.rawValue), reason.map { .text($0.rawValue) } ?? .null])
    }

    /// After an end without order. Only a run of the item takes the mark back, never an opening.
    private func markPartialData(hasRestarted: Bool) throws {
        // By the states, so that it does not read the rows of all that has ended.
        let unfinished = """
            FROM items INDEXED BY items_by_job_and_state
            WHERE job_id IN (SELECT id FROM jobs) AND state IN (\(Self.statesWithPartialData))
            """
        if hasRestarted {
            // Whatever else the row says: after a power loss it can be older than what is on the disk or the server,
            // because only the opening waits for the disk.
            try database.run("UPDATE items SET distrusts_partial_data = 1 WHERE id IN (SELECT id \(unfinished))")
            // Its clean-up would delete the old file for the new one, which can be damaged.
            try database.run(
                """
                UPDATE items SET distrusts_partial_data = 1 WHERE id IN (
                    SELECT id FROM items INDEXED BY items_by_job_and_state
                    WHERE job_id IN (SELECT id FROM jobs) AND state = '\(JobItem.State.cancelled.rawValue)'
                    AND step = '\(TransferItem.Step.replacing.rawValue)')
                """)
            return
        }
        // What the engine wrote to a local file is there, although the process is gone. A server can lack a part in the
        // middle, until it has acknowledged all of it: then the step is another one.
        let writing = try select(
            ["id", "destination"],
            """
            \(unfinished) AND (temp_name IS NOT NULL AND step = '\(TransferItem.Step.none.rawValue)'
                OR step = '\(TransferItem.Step.continuing.rawValue)')
            """
        ) { row -> (id: JobItemID, destination: Location?) in
            (try row.integer("id"), try row.optional("destination", row.location))
        }
        for item in writing {
            guard let destination = item.destination, destination.fileSystem != .local else { continue }
            try database.run("UPDATE items SET distrusts_partial_data = 1 WHERE id = ?", [.integer(item.id)])
        }
    }

    // MARK: A damaged file

    private static func meansDamage(_ error: any Error) -> Bool {
        switch error {
        case let error as DatabaseError: error.meansDamage
        case JournalError.unknownSchema, JournalError.unreadable: true
        default: false
        }
    }

    private static func log(of file: URL) -> URL { URL(fileURLWithPath: file.path + "-wal") }

    /// 0 also if there is no file.
    private static func size(of file: URL) -> Int {
        // A URL keeps what it has read, so not from `file` itself.
        (try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }

    /// Renames the closed journal with the files that belong to it, and returns its new place. Overwrites nothing.
    static func setAside(in directory: URL, at date: Date) throws -> URL {
        let files = FileManager.default
        let time = date.formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        let endings = ["", "-wal", "-shm"]
        func path(_ name: String, _ ending: String) -> String { directory.appendingPathComponent(name).path + ending }

        var name = "journal-corrupt-\(time).sqlite"
        var number = 1
        while endings.contains(where: { files.fileExists(atPath: path(name, $0)) }) {
            number += 1
            name = "journal-corrupt-\(time)-\(number).sqlite"
        }
        // The database first: without it, what is left of an interrupted renaming is never taken for a journal.
        let present = endings.filter { files.fileExists(atPath: path(fileName, $0)) }
        for ending in present { try files.moveItem(atPath: path(fileName, ending), toPath: path(name, ending)) }
        return URL(fileURLWithPath: path(name, present.first ?? ""))
    }

    /// The last call of an engine that shuts down in order.
    package func markCleanShutdown() throws {
        try write { try database.run("UPDATE meta SET clean_shutdown = 1") }
    }

    /// The id for the next item that expansion discovers.
    package func makeItemID() -> JobItemID {
        lastItemID += 1
        return lastItemID
    }

    // MARK: Writing

    /// Records a new job and the items that it has already, in one transaction.
    package func add(_ job: TransferJob, items: [TransferItem] = []) throws {
        let fixed: [(String, Value)] = [
            ("id", Value(job.job.id)),
            ("priority_class", .text(job.job.priorityClass.rawValue)),
            ("group_id", job.job.groupID.map(Value.init) ?? .null),
            ("created_at", Value(job.job.createdAt)),
        ]
        let fields = try fixed + changingFields(of: job)
        let spec = try encode(job.job.spec)
        let sync = try encode(job.sync)
        let updatedAt = Value(now())
        try write {
            try database.run(Self.insert(into: "jobs", fields.map(\.0)), fields.map(\.1))
            try database.run(
                "INSERT INTO job_specs (job_id, spec, sync) VALUES (?, ?, ?)", [Value(job.job.id), spec, sync])
            try save(items, updatedAt: updatedAt)
        }
    }

    /// Only for what Retry changes in it.
    package func replaceSpec(of job: Job) throws {
        let spec = try encode(job.spec)
        try write { try database.run("UPDATE job_specs SET spec = ? WHERE job_id = ?", [spec, Value(job.id)]) }
    }

    /// Records where each of `jobs` stands in the queue, and nothing else of them, in one transaction.
    package func reposition(_ jobs: [TransferJob]) throws {
        try write {
            for job in jobs {
                try database.run(
                    "UPDATE jobs SET queue_position = ? WHERE id = ?",
                    [Value(job.job.queuePosition), Value(job.job.id)])
                guard database.changes == 1 else { throw JournalError.unknownJob(job.job.id) }
            }
        }
    }

    /// Records in one transaction the job as it is now and the items that were discovered or changed.
    /// `listed` are the directories that have no more children to come than those in `items`; `discovered` are those to
    /// list later. The items in `removed` go.
    package func save(
        _ job: TransferJob, items: [TransferItem] = [], removed: [JobItemID] = [], listed: [JobItemID] = [],
        discovered: [PendingDirectory] = []
    ) throws {
        let id = Value(job.job.id)
        let fields = try changingFields(of: job)
        let updatedAt = Value(now())
        try write {
            let assignments = fields.map { "\($0.0) = ?" }.joined(separator: ", ")
            try database.run("UPDATE jobs SET \(assignments) WHERE id = ?", fields.map(\.1) + [id])
            guard database.changes == 1 else { throw JournalError.unknownJob(job.job.id) }
            for item in removed { try database.run("DELETE FROM items WHERE id = ?", [.integer(item)]) }
            try save(items, updatedAt: updatedAt)
            for directory in listed {
                try database.run("DELETE FROM pending_dirs WHERE item_id = ?", [.integer(directory)])
            }
            for directory in discovered {
                try database.run(
                    "INSERT INTO pending_dirs (job_id, item_id, source, depth) VALUES (?, ?, ?, ?)",
                    [
                        id, .integer(directory.itemID), try encode(directory.source),
                        Value(directory.depth),
                    ])
            }
        }
    }

    /// See `TransferItem.forgetPartialData`.
    package func forgetPartialData(of ids: [JobItemID]) throws {
        let updatedAt = Value(now())
        try write {
            var items = try ids.compactMap(item)
            for index in items.indices { items[index].forgetPartialData() }
            try save(items, updatedAt: updatedAt)
        }
    }

    /// Reduces the items of jobs that ended more than 7 days ago to the failed ones and what Retry needs with them
    /// (transfers.md section 14.2): the folders that they are in, and what tells the lister that a source or a child
    /// has its item already. Also what was skipped in a moved folder, which therefore stays. `inMemory` are the ended
    /// jobs that the queue still has something to do for. They keep everything.
    package func removeOldItems(at date: Date? = nil, besides inMemory: [JobID] = []) throws {
        let failed = "'\(JobItem.State.failed.rawValue)'"
        let oldest = Self.oldestKept(at: date ?? now())
        try write {
            try database.run(
                """
                WITH RECURSIVE
                old (id, can_retry) AS (
                    SELECT id, state IN (\(Self.list([JobState.failed, .completedWithErrors]))) FROM jobs
                    WHERE state IN (\(Self.terminalStates)) AND finished_at < ?
                    AND id NOT IN (\(inMemory.map { _ in "?" }.joined(separator: ", ")))),
                kept (id, parent_id) AS (
                    SELECT items.id, parent_item_id FROM old JOIN items ON job_id = old.id
                    WHERE state = \(failed) OR can_retry
                    AND (parent_item_id IS NULL
                        OR state = '\(JobItem.State.skipped.rawValue)' AND remove_source_after <> 0)
                    UNION
                    SELECT items.id, parent_item_id FROM kept JOIN items ON items.id = parent_id)
                DELETE FROM items WHERE job_id IN (SELECT id FROM old) AND id NOT IN (SELECT id FROM kept)
                AND NOT EXISTS (
                    SELECT 1 FROM items AS folder WHERE folder.id = items.parent_item_id AND folder.state = \(failed))
                """, [Value(oldest)] + inMemory.map { Value($0) })
        }
        itemsRemovedUpTo = oldest
    }

    private static func oldestKept(at date: Date) -> Date { date.addingTimeInterval(-keptItemRows) }

    /// Whether `removeOldItems` and `jobsOverLimit` can have something to do. Reads no items. `finishedAt` is that of a
    /// job which the queue no longer has in memory: `removeOldItems` can have left it out.
    package func dueRetention(at date: Date, after finishedAt: Date?) throws -> (oldItems: Bool, jobs: Bool) {
        if let finishedAt { itemsRemovedUpTo = min(itemsRemovedUpTo, finishedAt) }
        let (count, old) = ("COUNT(*)", "TOTAL(finished_at >= ? AND finished_at < ?) > 0")
        let due = try select(
            [count, old], "FROM jobs WHERE state IN (\(Self.terminalStates))",
            [Value(itemsRemovedUpTo), Value(Self.oldestKept(at: date))]
        ) { (oldItems: try $0.bool(old), jobs: try $0.int(count) > Self.keptTerminalJobs) }
        return due.first ?? (false, false)
    }

    /// The jobs beyond the 1,000 that are kept: first the completed ones, then the others, and of each kind those that
    /// ended first. The 100 that ended last count as others, because the app reads the items of a job that has just
    /// completed, for Undo. The caller deletes the partial data of their failed items, which only the journal knows, and
    /// then calls `remove`.
    /// Without those with a renamed file that still has its temporary name: only its row knows the others.
    package func jobsOverLimit() throws -> [JobID] {
        try select(
            ["id"],
            """
            FROM jobs WHERE state IN (\(Self.terminalStates))
            ORDER BY state = '\(JobState.completed.rawValue)' AND rowid NOT IN (
                SELECT rowid FROM jobs WHERE state IN (\(Self.terminalStates))
                ORDER BY finished_at DESC, rowid DESC LIMIT 100
            ), finished_at DESC, rowid DESC
            LIMIT -1 OFFSET \(Self.keptTerminalJobs)
            """
        ) { try $0.uuid("id") }.filter {
            try !items(of: $0, in: [.failed, .cancelled]).contains(where: \.holdsTemporaryName)
        }
    }

    /// The jobs in state `completed` that ended before `limit`.
    package func completedJobs(endedBefore limit: Date) throws -> [JobID] {
        try select(
            ["id"], "FROM jobs WHERE state = '\(JobState.completed.rawValue)' AND finished_at < ?", [Value(limit)]
        ) { try $0.uuid("id") }
    }

    /// Removes jobs with everything that belongs to them.
    package func remove(_ jobs: [JobID]) throws {
        try write {
            for job in jobs { try database.run("DELETE FROM jobs WHERE id = ?", [Value(job)]) }
        }
    }

    private static let terminalStates = list(JobState.allCases.filter(\.isTerminal))

    /// For `IN`.
    private static func list<State: RawRepresentable<String>>(_ states: [State]) -> String {
        states.map { "'\($0.rawValue)'" }.joined(separator: ", ")
    }

    // MARK: Reading

    /// Every job, in queue order.
    package func jobs() throws -> [TransferJob] {
        try select(
            Self.jobColumns,
            "FROM jobs JOIN job_specs ON job_id = id ORDER BY queue_position, created_at, jobs.rowid", read: Self.job)
    }

    /// Nil if the journal does not have it.
    package func job(_ id: JobID) throws -> TransferJob? {
        try select(
            Self.jobColumns, "FROM jobs JOIN job_specs ON job_id = id WHERE id = ?", [Value(id)], read: Self.job
        ).first
    }

    package func contains(_ job: JobID) throws -> Bool {
        try !select(["id"], "FROM jobs WHERE id = ?", [Value(job)]) { try $0.uuid("id") }.isEmpty
    }

    /// Nil without jobs.
    package func lastQueuePosition() throws -> Int? {
        let last = "MAX(queue_position)"
        return try select([last], "FROM jobs") { try $0.optional(last, $0.int) }.first ?? nil
    }

    /// The items of a job, in discovery order.
    package func items(of job: JobID) throws -> [TransferItem] {
        try select(Self.itemColumns, "FROM items WHERE job_id = ? ORDER BY id", [Value(job)], read: Self.item)
    }

    /// At most `limit` of them, after the first `offset`.
    package func items(of job: JobID, offset: Int, limit: Int) throws -> [TransferItem] {
        // The index has the ids of the job, but not in order. So only ids are sorted, and no other row is read.
        try select(
            Self.itemColumns,
            "FROM items WHERE id IN (SELECT id FROM items WHERE job_id = ? ORDER BY id LIMIT ? OFFSET ?) ORDER BY id",
            [Value(job), Value(limit), Value(offset)], read: Self.item)
    }

    /// Those of them that are in one of `states`.
    package func items(of job: JobID, in states: Set<JobItem.State>) throws -> [TransferItem] {
        let marks = states.map { _ in "?" }.joined(separator: ", ")
        return try select(
            Self.itemColumns, "FROM items WHERE job_id = ? AND state IN (\(marks)) ORDER BY id",
            [Value(job)] + states.map { .text($0.rawValue) }, read: Self.item)
    }

    /// The items of all jobs that have failed, or not ended, and whose next run depends on nobody else having written
    /// at their destination (`TransferItem.dependsOnDestination`).
    package func itemsWithPartialData() throws -> [TransferItem] {
        try select(Self.itemColumns, Self.withPartialData, read: Self.item).filter(\.dependsOnDestination)
    }

    /// By job, so that the items of all jobs are not read. A conflict is encoded, so any will do here.
    package static let withPartialData = """
        FROM items INDEXED BY items_by_job_and_state
        WHERE job_id IN (SELECT id FROM jobs) AND state IN (\(statesWithPartialData))
        AND (temp_name IS NOT NULL OR direct_partial <> 0 OR conflict IS NOT NULL OR step NOT IN (
            '\(TransferItem.Step.none.rawValue)', '\(TransferItem.Step.madeFolder.rawValue)'))
        """

    private static let statesWithPartialData = list(JobItem.State.allCases.filter { !$0.isTerminal || $0 == .failed })

    /// The ended items of the job of which its summary says something, in the order of their ids: those that failed, and
    /// others with a warning. Without `job`, those of all jobs that have not ended.
    package func itemsOfSummary(of job: JobID? = nil) throws -> [TransferItem] {
        let silent: [JobItem.Verification] = [.notRun, .passed, .failed]
        return try select(
            Self.itemColumns,
            """
            FROM items WHERE job_id IN (\(job == nil ? Self.unfinishedJobs : "?"))
            AND state IN (\(Self.list([JobItem.State.failed, .done, .skipped])))
            AND (state = '\(JobItem.State.failed.rawValue)' OR (warnings <> ? OR verification NOT IN (?, ?, ?))) ORDER BY id
            """, (job.map { [Value($0)] } ?? []) + [try encode([String]())] + silent.map { try encode($0) },
            read: Self.item)
    }

    /// The directory of each item of the job that is skipped or failed; nil is for the top level.
    package func parentsOfUnfinished(of job: JobID) throws -> [(parent: JobItemID?, hasFailed: Bool)] {
        let states = Self.list([JobItem.State.failed, .skipped])
        return try select(
            ["parent_item_id", "state"], "FROM items WHERE job_id = ? AND state IN (\(states))", [Value(job)]
        ) {
            let state: JobItem.State = try $0.named("state")
            return (try $0.optional("parent_item_id", $0.integer), state == .failed)
        }
    }

    /// Nil if the journal does not have it.
    package func item(_ id: JobItemID) throws -> TransferItem? {
        try select(Self.itemColumns, "FROM items WHERE id = ?", [.integer(id)], read: Self.item).first
    }

    /// The directory of an item. Nil also if the journal does not have the item.
    package func parent(of id: JobItemID) throws -> JobItemID? {
        let parent = "parent_item_id"
        return try select([parent], "FROM items WHERE id = ?", [.integer(id)]) {
            try $0.optional(parent, $0.integer)
        }.first ?? nil
    }

    // MARK: Reading what an earlier engine has left

    /// One query for all jobs each, because there can be very many items.
    private static let unfinishedJobs = "SELECT id FROM jobs WHERE state NOT IN (\(terminalStates))"

    /// The jobs that have not ended, in queue order.
    package func unfinishedJobs() throws -> [TransferJob] {
        try select(
            Self.jobColumns,
            """
            FROM jobs JOIN job_specs ON job_id = id WHERE state NOT IN (\(Self.terminalStates))
            ORDER BY queue_position, created_at, jobs.rowid
            """, read: Self.job)
    }

    /// The items of those jobs that have not ended, and the ended directories that are still to list. Those of one job
    /// are not in the order of their ids.
    package func unfinishedItems() throws -> [TransferItem] {
        let live = Self.list(JobItem.State.allCases.filter { !$0.isTerminal })
        let items = try selectItems(
            """
            FROM items INDEXED BY items_by_job_and_state WHERE job_id IN (\(Self.unfinishedJobs)) AND state IN (\(live))
            """)
        return try items
            + select(
                Self.itemColumns,
                """
                FROM items WHERE id IN (SELECT item_id FROM pending_dirs WHERE job_id IN (\(Self.unfinishedJobs)))
                AND state NOT IN (\(live))
                """, read: Self.item)
    }

    /// The directories of those jobs that are still to list.
    package func unlistedDirectories() throws -> Set<JobItemID> {
        Set(
            try select(["item_id"], "FROM pending_dirs WHERE job_id IN (\(Self.unfinishedJobs))") {
                try $0.integer("item_id")
            })
    }

    /// The items of all jobs for which `TransferItem.owesCleanUp` is true.
    package func itemsOwedCleanUp() throws -> [TransferItem] {
        try select(
            Self.itemColumns,
            """
            FROM items INDEXED BY items_by_job_and_state
            WHERE job_id IN (SELECT id FROM jobs) AND state = '\(JobItem.State.cancelled.rawValue)'
            AND (temp_name IS NOT NULL OR direct_partial <> 0 OR was_interrupted <> 0
                OR step = '\(TransferItem.Step.replacing.rawValue)')
            """, read: Self.item
        ).filter(\.owesCleanUp)
    }

    /// The items of one directory, or those without one, that come after the item `last`, in the order of their ids and
    /// at most `limit` of them. `name` is that of the destination as it was found, and `folder` is where that is; nil without one.
    package func destinationNames(
        in directory: JobItemID?, of job: JobID, after last: JobItemID, limit: Int
    ) throws -> [(id: JobItemID, name: FileName?, folder: Location?)] {
        // The plus keeps SQLite from using the index on `job_id`: that on the directory has the ids in order.
        let place = directory == nil ? "parent_item_id IS NULL" : "parent_item_id = ?"
        return try select(
            ["id", "destination"], "FROM items WHERE \(place) AND id > ? AND +job_id = ? ORDER BY id LIMIT ?",
            (directory.map { [.integer($0)] } ?? []) + [.integer(last), Value(job), Value(limit)]
        ) {
            let destination: Location? = try $0.optional("destination", $0.location)
            return (try $0.integer("id"), destination?.path.components.last, destination?.parent)
        }
    }

    /// The directories still to list, in the order in which expansion lists them.
    package func pendingDirectories(of job: JobID) throws -> [PendingDirectory] {
        try select(
            ["item_id", "source", "depth"], "FROM pending_dirs WHERE job_id = ? ORDER BY depth, item_id",
            [Value(job)]
        ) {
            PendingDirectory(
                itemID: try $0.integer("item_id"), source: try $0.decoded("source"), depth: try $0.int("depth"))
        }
    }

    /// How many items of the job have no parent. Expansion makes one for each source.
    package func topLevelItemCount(of job: JobID) throws -> Int {
        // The plus keeps SQLite from using the index on `job_id`, with which it reads every item of the job.
        try select(
            ["COUNT(*)"], "FROM items WHERE +job_id = ? AND parent_item_id IS NULL", [Value(job)]
        ) { try $0.int("COUNT(*)") }.first ?? 0
    }

    /// Where the items of the job without a parent come from and what they are called at the destination, for each source
    /// that has its item. The name is nil without a destination.
    package func topLevelSources(of job: JobID) throws -> [(source: Location, name: FileName?)] {
        try select(
            ["source", "destination"], "FROM items WHERE +job_id = ? AND parent_item_id IS NULL ORDER BY id",
            [Value(job)]
        ) {
            let source: Location? = try $0.optional("source", $0.location)
            let destination: Location? = try $0.optional("destination", $0.location)
            return source.map { ($0, destination?.path.components.last) }
        }.compactMap(\.self)
    }

    /// The names of the children that are already recorded for a directory whose listing was interrupted.
    package func childNames(of directory: JobItemID) throws -> Set<FileName> {
        let names = try select(["source"], "FROM items WHERE parent_item_id = ?", [.integer(directory)]) {
            let source: Location? = try $0.optional("source", $0.location)
            return source?.path.components.last
        }
        return Set(names.compactMap(\.self))
    }

    // MARK: Rows

    private typealias Value = Database.Value

    private func write(_ body: () throws -> Void) throws {
        if let refusal { throw refusal }
        try beforeWrite()
        try database.transaction(body)
        afterWrite()
    }

    /// Inserts the items, or updates those that are there. Only inside a transaction.
    private func save(_ items: [TransferItem], updatedAt: Value) throws {
        for item in items {
            try database.run(Self.saveItem, try values(of: item) + [updatedAt])
        }
    }

    /// Reads `columns` of the rows that `clauses` selects.
    private func select<Element>(
        _ columns: [String], _ clauses: String, _ values: [Value] = [], read: (Row) throws -> Element
    ) throws -> [Element] {
        let positions = Self.positions(of: columns)
        let decoder = RowDecoder()
        return try database.run("SELECT \(columns.joined(separator: ", ")) \(clauses)", values) {
            try read(Row(columns: positions, values: $0, decoder: decoder))
        }
    }

    private static func positions(of columns: [String]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: zip(columns, columns.indices))
    }

    /// The same for very many items. Decoding takes nearly all of the time, so all cores take part in it.
    private func selectItems(_ clauses: String) throws -> [TransferItem] {
        let rows = try database.run("SELECT \(Self.itemColumns.joined(separator: ", ")) \(clauses)")
        let positions = Self.positions(of: Self.itemColumns)
        let size = 1000
        let parts = Mutex<[Int: Result<[TransferItem], any Error>]>([:])
        DispatchQueue.concurrentPerform(iterations: (rows.count + size - 1) / size) { part in
            let decoder = RowDecoder()
            let own = rows[(part * size)..<min(rows.count, (part + 1) * size)]
            let items = Result {
                try own.map { try Self.item(Row(columns: positions, values: $0, decoder: decoder)) }
            }
            parts.withLock { $0[part] = items }
        }
        return try parts.withLock { $0 }.sorted { $0.key < $1.key }.flatMap { try $0.value.get() }
    }

    private static func insert(into table: String, _ columns: [String]) -> String {
        let marks = columns.map { _ in "?" }.joined(separator: ", ")
        return "INSERT INTO \(table) (\(columns.joined(separator: ", "))) VALUES (\(marks))"
    }

    private func encode(_ value: (some Encodable)?) throws -> Value {
        try value.map { .blob(try encoder.encode($0)) } ?? .null
    }

    /// The columns of a job that can change after `add`.
    private func changingFields(of job: TransferJob) throws -> [(String, Value)] {
        let counters = job.job.counters
        return [
            ("queue_position", Value(job.job.queuePosition)),
            ("state", .text(job.job.state.rawValue)),
            ("pause_reason", job.job.pauseReason.map { .text($0.rawValue) } ?? .null),
            ("expansion_complete", Value(counters.expansionComplete)),
            ("items_total", Value(counters.itemsTotal)),
            ("items_done", Value(counters.itemsDone)),
            ("items_failed", Value(counters.itemsFailed)),
            ("items_skipped", Value(counters.itemsSkipped)),
            ("bytes_total", Value(counters.bytesTotal)),
            ("bytes_done", Value(counters.bytesDone)),
            ("pending_decisions", Value(counters.pendingDecisions)),
            ("remembered_choices", try encode(job.rememberedChoices)),
            ("summary", try encode(job.job.summary)),
            ("started_at", job.job.startedAt.map(Value.init) ?? .null),
            ("finished_at", job.job.finishedAt.map(Value.init) ?? .null),
            ("expansion_failure", try encode(job.expansionFailure)),
        ]
    }

    private static let jobColumns = [
        "id", "spec", "priority_class", "queue_position", "group_id", "state", "pause_reason", "expansion_complete",
        "items_total", "items_done", "items_failed", "items_skipped", "bytes_total", "bytes_done", "pending_decisions",
        "remembered_choices", "summary", "created_at", "started_at", "finished_at", "expansion_failure", "sync",
    ]

    private static func job(_ row: Row) throws -> TransferJob {
        let counters = JobCounters(
            expansionComplete: try row.bool("expansion_complete"), itemsTotal: try row.int("items_total"),
            itemsDone: try row.int("items_done"), itemsFailed: try row.int("items_failed"),
            itemsSkipped: try row.int("items_skipped"), bytesTotal: try row.unsigned("bytes_total"),
            bytesDone: try row.unsigned("bytes_done"), pendingDecisions: try row.int("pending_decisions"))
        let job = Job(
            id: try row.uuid("id"), spec: try row.decoded("spec"), priorityClass: try row.named("priority_class"),
            queuePosition: try row.int("queue_position"), groupID: try row.optional("group_id", row.uuid),
            state: try row.named("state"), pauseReason: try row.optional("pause_reason", row.named),
            counters: counters, createdAt: try row.date("created_at"),
            startedAt: try row.optional("started_at", row.date),
            finishedAt: try row.optional("finished_at", row.date),
            summary: try row.optional("summary", row.decoded))
        return TransferJob(
            journalled: job, rememberedChoices: try row.decoded("remembered_choices"),
            expansionFailure: try row.optional("expansion_failure", row.decoded),
            sync: try row.optional("sync", row.decoded))
    }

    /// In the order of `values(of:)`.
    private static let itemColumns = [
        "id", "job_id", "parent_item_id", "kind", "action", "source", "destination", "temp_name", "source_snapshot",
        "size", "bytes_done", "state", "step", "attempts", "remove_source_after", "last_error", "conflict",
        "result_path", "was_server_side", "verification", "warnings", "previous_attributes", "result_snapshot",
        "direct_partial", "was_interrupted", "distrusts_partial_data", "upload_id", "expectation",
    ]

    private static let saveItem: String = {
        let columns = itemColumns + ["updated_at"]
        // Setting the others, which never change, would write their index again.
        let updates = columns.filter { !["id", "job_id", "parent_item_id"].contains($0) }
            .map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        return insert(into: "items", columns) + " ON CONFLICT (id) DO UPDATE SET \(updates)"
    }()

    private func values(of entry: TransferItem) throws -> [Value] {
        let item = entry.item
        return [
            .integer(item.id),
            Value(item.jobID),
            entry.parentItemID.map { .integer($0) } ?? .null,
            .text(item.kind.rawValue),
            .text(item.action.rawValue),
            try encode(item.source),
            try encode(item.destination),
            try encode(entry.tempName),
            try encode(entry.sourceSnapshot),
            Value(item.size),
            Value(item.bytesDone),
            .text(item.state.rawValue),
            .text(entry.step.rawValue),
            Value(entry.attempts),
            Value(entry.removeSourceAfter),
            try encode(item.lastError),
            try encode(item.conflict),
            try encode(item.resultPath),
            Value(item.wasServerSide),
            try encode(item.verification),
            try encode(item.warnings),
            try encode(item.previousAttributes),
            try encode(item.resultSnapshot),
            Value(entry.isDirectPartial),
            Value(entry.wasInterrupted),
            Value(entry.distrustsPartialData),
            entry.uploadID.map { .text($0) } ?? .null,
            try encode(entry.expectation),
        ]
    }

    private static func item(_ row: Row) throws -> TransferItem {
        let item = JobItem(
            id: try row.integer("id"), jobID: try row.uuid("job_id"), kind: try row.named("kind"),
            action: try row.named("action"), source: try row.optional("source", row.location),
            destination: try row.optional("destination", row.location), size: try row.unsigned("size"),
            bytesDone: try row.unsigned("bytes_done"), state: try row.named("state"),
            lastError: try row.optional("last_error", row.decoded),
            conflict: try row.optional("conflict", row.decoded),
            resultPath: try row.optional("result_path", row.decoded),
            resultSnapshot: try row.optional("result_snapshot", row.decoded),
            wasServerSide: try row.bool("was_server_side"),
            verification: try row.decoded("verification"),
            warnings: try row.decoded("warnings"),
            previousAttributes: try row.optional("previous_attributes", row.decoded))
        return TransferItem(
            item: item, parentItemID: try row.optional("parent_item_id", row.integer),
            tempName: try row.optional("temp_name", row.decoded),
            sourceSnapshot: try row.optional("source_snapshot", row.decoded), step: try row.named("step"),
            attempts: try row.int("attempts"), removeSourceAfter: try row.bool("remove_source_after"),
            isDirectPartial: try row.bool("direct_partial"), uploadID: try row.optional("upload_id", row.text),
            wasInterrupted: try row.bool("was_interrupted"),
            distrustsPartialData: try row.bool("distrusts_partial_data"),
            expectation: try row.optional("expectation", row.decoded))
    }
}
