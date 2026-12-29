import EngineProtocol
import Foundation
import VFS

package enum JournalError: Error, Equatable {
    /// Written by another version of the engine. The file is left as it was.
    case unknownSchema(version: Int64)
    /// The job was never added, or retention has removed it.
    case unknownJob(JobID)
    /// A stored value is not what this column holds.
    case unreadable(column: String)
}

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
    package let previousRun: PreviousRun?
    /// Called after each write, before the call that made it returns. For tests.
    package var afterWrite: () -> Void = {}
    /// Called before each write; if it throws, nothing is written. For tests.
    package var beforeWrite: () throws -> Void = {}

    private let database: Database
    private let now: () -> Date
    private var lastItemID: JobItemID
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Opens the journal in `directory`, or creates both.
    package init(directory: URL, engineBuild: String, now: @escaping () -> Date = { Date() }) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        let database = try Database(path: directory.appendingPathComponent(Self.fileName).path)
        try database.execute("PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON")
        // Only this write waits for the disk. If a power loss undid it, the journal would say that the engine had
        // shut down in order, and partial files that never reached the disk would be resumed.
        try database.execute("PRAGMA synchronous = FULL; PRAGMA fullfsync = ON")
        let openedAt = Value(now())
        previousRun = try database.transaction {
            try database.execute(Self.metaSchema)
            let meta = try database.run("SELECT schema_version, last_opened_at, clean_shutdown FROM meta").first
            guard let meta else {
                try database.execute(Self.schema)
                try database.run(
                    "INSERT INTO meta (schema_version, engine_build, clean_shutdown, last_opened_at) VALUES (?, ?, 0, ?)",
                    [.integer(Self.schemaVersion), .text(engineBuild), openedAt])
                return nil
            }
            guard case .integer(let version) = meta[0] else { throw JournalError.unreadable(column: "schema_version") }
            guard version == Self.schemaVersion else { throw JournalError.unknownSchema(version: version) }
            guard case .real(let seconds) = meta[1] else { throw JournalError.unreadable(column: "last_opened_at") }
            try database.run(
                "UPDATE meta SET engine_build = ?, clean_shutdown = 0, last_opened_at = ?",
                [.text(engineBuild), openedAt])
            return PreviousRun(
                openedAt: Date(timeIntervalSinceReferenceDate: seconds), endedCleanly: meta[2] == .integer(1))
        }
        try database.execute("PRAGMA synchronous = NORMAL; PRAGMA fullfsync = OFF")
        // Kept by SQLite also when the rows are gone, so an id is never used twice.
        if case .integer(let id)? = try database.run("SELECT seq FROM sqlite_sequence WHERE name = 'items'").first?[0] {
            lastItemID = id
        } else {
            lastItemID = 0
        }
        self.database = database
        self.now = now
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
        let updatedAt = Value(now())
        try write {
            try database.run(Self.insert(into: "jobs", fields.map(\.0)), fields.map(\.1))
            try database.run("INSERT INTO job_specs (job_id, spec) VALUES (?, ?)", [Value(job.job.id), spec])
            try save(items, updatedAt: updatedAt)
        }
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

    /// Reduces the items of jobs that ended more than 7 days ago to the failed ones (transfers.md section 14.2).
    package func removeOldItems() throws {
        try write {
            try database.run(
                """
                DELETE FROM items WHERE state <> '\(JobItem.State.failed.rawValue)'
                AND job_id IN (SELECT id FROM jobs WHERE state IN (\(Self.terminalStates)) AND finished_at < ?)
                """, [Value(now().addingTimeInterval(-Self.keptItemRows))])
        }
    }

    /// The jobs beyond the 1,000 that ended last. The caller deletes the partial data of their failed items, which
    /// only the journal knows, and then calls `remove`.
    package func jobsOverLimit() throws -> [JobID] {
        try select(
            ["id"],
            """
            FROM jobs WHERE state IN (\(Self.terminalStates))
            ORDER BY finished_at DESC, rowid DESC LIMIT -1 OFFSET \(Self.keptTerminalJobs)
            """
        ) { try $0.uuid("id") }
    }

    /// Removes jobs with everything that belongs to them.
    package func remove(_ jobs: [JobID]) throws {
        try write {
            for job in jobs { try database.run("DELETE FROM jobs WHERE id = ?", [Value(job)]) }
        }
    }

    private static let terminalStates =
        JobState.allCases.filter(\.isTerminal).map { "'\($0.rawValue)'" }.joined(separator: ", ")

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

    private static let statesWithPartialData =
        JobItem.State.allCases.filter { !$0.isTerminal || $0 == .failed }.map { "'\($0.rawValue)'" }
        .joined(separator: ", ")

    /// The ended items of the job of which its summary says something, in the order of their ids: those that failed, and
    /// others with a warning.
    package func itemsOfSummary(of job: JobID) throws -> [TransferItem] {
        let silent: [JobItem.Verification] = [.notRun, .passed, .failed]
        return try select(
            Self.itemColumns,
            """
            FROM items WHERE job_id = ? AND (state = '\(JobItem.State.failed.rawValue)'
            OR state IN ('\(JobItem.State.done.rawValue)', '\(JobItem.State.skipped.rawValue)')
            AND (warnings <> ? OR verification NOT IN (?, ?, ?))) ORDER BY id
            """, [Value(job), try encode([String]())] + silent.map { try encode($0) }, read: Self.item)
    }

    /// The directory of each item of the job that is skipped or failed; nil is for the top level.
    package func parentsOfUnfinished(of job: JobID) throws -> [(parent: JobItemID?, hasFailed: Bool)] {
        let states = [JobItem.State.failed, .skipped].map { "'\($0.rawValue)'" }.joined(separator: ", ")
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

    /// The items of one directory, or those without one, that come after the item `last`, in the order of their ids and
    /// at most `limit` of them. `name` is that of the destination as it was found, and nil without one.
    package func destinationNames(
        in directory: JobItemID?, of job: JobID, after last: JobItemID, limit: Int
    ) throws -> [(id: JobItemID, name: FileName?)] {
        // The plus keeps SQLite from using the index on `job_id`: that on the directory has the ids in order.
        let place = directory == nil ? "parent_item_id IS NULL" : "parent_item_id = ?"
        return try select(
            ["id", "destination"], "FROM items WHERE \(place) AND id > ? AND +job_id = ? ORDER BY id LIMIT ?",
            (directory.map { [.integer($0)] } ?? []) + [.integer(last), Value(job), Value(limit)]
        ) {
            let destination: Location? = try $0.optional("destination", $0.decoded)
            return (try $0.integer("id"), destination?.path.components.last)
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
            let source: Location? = try $0.optional("source", $0.decoded)
            let destination: Location? = try $0.optional("destination", $0.decoded)
            return source.map { ($0, destination?.path.components.last) }
        }.compactMap(\.self)
    }

    /// The names of the children that are already recorded for a directory whose listing was interrupted.
    package func childNames(of directory: JobItemID) throws -> Set<FileName> {
        let names = try select(["source"], "FROM items WHERE parent_item_id = ?", [.integer(directory)]) {
            let source: Location? = try $0.optional("source", $0.decoded)
            return source?.path.components.last
        }
        return Set(names.compactMap(\.self))
    }

    // MARK: Rows

    private typealias Value = Database.Value

    private func write(_ body: () throws -> Void) throws {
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
        let positions = Dictionary(uniqueKeysWithValues: zip(columns, columns.indices))
        return try database.run("SELECT \(columns.joined(separator: ", ")) \(clauses)", values) {
            try read(Row(columns: positions, values: $0, decoder: decoder))
        }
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
        ]
    }

    private static let jobColumns = [
        "id", "spec", "priority_class", "queue_position", "group_id", "state", "pause_reason", "expansion_complete",
        "items_total", "items_done", "items_failed", "items_skipped", "bytes_total", "bytes_done", "pending_decisions",
        "remembered_choices", "summary", "created_at", "started_at", "finished_at",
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
        return TransferJob(journalled: job, rememberedChoices: try row.decoded("remembered_choices"))
    }

    /// In the order of `values(of:)`.
    private static let itemColumns = [
        "id", "job_id", "parent_item_id", "kind", "action", "source", "destination", "temp_name", "source_snapshot",
        "size", "bytes_done", "state", "step", "attempts", "remove_source_after", "last_error", "conflict",
        "result_path", "was_server_side", "verification", "warnings", "previous_attributes", "result_snapshot",
        "direct_partial",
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
        ]
    }

    private static func item(_ row: Row) throws -> TransferItem {
        let item = JobItem(
            id: try row.integer("id"), jobID: try row.uuid("job_id"), kind: try row.named("kind"),
            action: try row.named("action"), source: try row.optional("source", row.decoded),
            destination: try row.optional("destination", row.decoded), size: try row.unsigned("size"),
            bytesDone: try row.unsigned("bytes_done"), state: try row.named("state"),
            lastError: try row.optional("last_error", row.decoded),
            conflict: try row.optional("conflict", row.decoded),
            resultPath: try row.optional("result_path", row.decoded),
            resultSnapshot: try row.optional("result_snapshot", row.decoded),
            wasServerSide: try row.bool("was_server_side"), verification: try row.decoded("verification"),
            warnings: try row.decoded("warnings"),
            previousAttributes: try row.optional("previous_attributes", row.decoded))
        return TransferItem(
            item: item, parentItemID: try row.optional("parent_item_id", row.integer),
            tempName: try row.optional("temp_name", row.decoded),
            sourceSnapshot: try row.optional("source_snapshot", row.decoded), step: try row.named("step"),
            attempts: try row.int("attempts"), removeSourceAfter: try row.bool("remove_source_after"),
            isDirectPartial: try row.bool("direct_partial"))
    }
}
