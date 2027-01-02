import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

private let day: TimeInterval = 24 * 60 * 60

private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: seconds)
}

private func location(_ names: String...) throws -> Location {
    Location(
        fileSystem: .connection(UUID()), path: try names.reduce(VFSPath.root) { try $0.appending($1) })
}

/// Runs `body` with a directory that does not exist yet, and deletes it afterwards.
func withDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

private func open(_ directory: URL, at now: @escaping () -> Date = { date(0) }) throws -> Journal {
    try Journal(directory: directory, engineBuild: "1", systemBootedAt: .distantPast, now: now)
}

/// A second connection, which sees only what has been committed.
private func observer(_ directory: URL) throws -> Database {
    try Database(path: directory.appendingPathComponent(Journal.fileName).path)
}

private func newJob(
    state: JobState = .queued, position: Int = 1, finishedAt: Date? = nil
) throws -> TransferJob {
    let spec = JobSpec(
        operation: .copy(sources: [SourceRef(location: try location("a"))], destinationDirectory: try location("b")))
    let none = JobCounters(
        expansionComplete: false, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
        bytesDone: 0, pendingDecisions: 0)
    return TransferJob(
        journalled: Job(
            id: JobID(), spec: spec, priorityClass: .user, queuePosition: position, groupID: nil, state: state,
            pauseReason: nil, counters: none, createdAt: date(0), startedAt: nil, finishedAt: finishedAt,
            summary: nil),
        rememberedChoices: [:])
}

private func newItem(
    _ id: JobItemID, of job: TransferJob, _ action: JobItem.Action = .copy, state: JobItem.State = .pending,
    size: UInt64 = 10
) throws -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: job.job.id, kind: .file, action: action, source: try location("a", "file \(id)"),
            destination: try location("b", "file \(id)"), size: size, bytesDone: 0, state: state, lastError: nil,
            conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
            warnings: [], previousAttributes: nil))
}

/// What a journal holds.
private struct Contents: Equatable {
    var jobs: [TransferJob]
    var items: [TransferItem]
    var directories: [PendingDirectory]
}

extension Contents {
    init(of journal: Journal) throws {
        jobs = try journal.jobs()
        items = try jobs.flatMap { try journal.items(of: $0.job.id) }
        directories = try jobs.flatMap { try journal.pendingDirectories(of: $0.job.id) }
    }
}

@Suite(.tags(.unit))
struct Unit_Transfer_Journal {
    // MARK: Written before it is acted on

    @Test func everyItemTransitionIsInTheFileBeforeTheCallerActs() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let observer = try observer(directory)
            for arrow in drawnItemArrows {
                var job = try newJob()
                try journal.add(job)
                var item = try newItem(journal.makeItemID(), of: job, state: arrow.from)
                job.add(item)
                try journal.save(job, items: [item])

                try job.update(&item) { $0.state = arrow.to }
                var log: [String] = []
                journal.afterWrite = {
                    let state = try? observer.run("SELECT state FROM items WHERE id = ?", [.integer(item.item.id)])
                    log.append("written \(state ?? [])")
                }
                try journal.save(job, items: [item])
                log.append("act")
                journal.afterWrite = {}
                #expect(log == ["written \([[Database.Value.text(arrow.to.rawValue)]])", "act"], "\(arrow)")
            }
        }
    }

    @Test func everyJobTransitionIsInTheFileBeforeTheCallerActs() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let observer = try observer(directory)
            for (position, arrow) in drawnJobArrows.enumerated() {
                var job = try newJob(state: arrow.from, position: position)
                try journal.add(job)

                try job.move(to: arrow.to, at: date(1))
                var log: [String] = []
                journal.afterWrite = {
                    let state = try? observer.run(
                        "SELECT state FROM jobs WHERE queue_position = ?", [.integer(Int64(position))])
                    log.append("written \(state ?? [])")
                }
                try journal.save(job)
                log.append("act")
                journal.afterWrite = {}
                #expect(log == ["written \([[Database.Value.text(arrow.to.rawValue)]])", "act"], "\(arrow)")
            }
        }
    }

    @Test func aWriteThatFailsThrowsAndLeavesNothingBehind() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            try journal.add(job)
            let before = job
            let item = try newItem(journal.makeItemID(), of: job)
            job.add(item)
            var written = false
            journal.afterWrite = { written = true }

            // Fails at its last statement: the directory's item does not exist.
            let unknown = PendingDirectory(itemID: 99, source: try location("a"), depth: 0)
            #expect(throws: DatabaseError.self) { try journal.save(job, items: [item], discovered: [unknown]) }

            #expect(!written)
            #expect(try journal.jobs() == [before])
            #expect(try journal.items(of: job.job.id).isEmpty)

            // The journal still works.
            try journal.save(job, items: [item])
            #expect(try journal.items(of: job.job.id) == [item])
        }
    }

    @Test func aJobIsAddedWithItsItemsInOneTransaction() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            let items = try (0..<2).map { _ in try newItem(journal.makeItemID(), of: job) }
            for item in items { job.add(item) }
            var writes = 0
            journal.afterWrite = { writes += 1 }

            // Fails at its last statement: the job of this item does not exist.
            let stray = try newItem(journal.makeItemID(), of: try newJob())
            #expect(throws: DatabaseError.self) { try journal.add(job, items: items + [stray]) }
            #expect(writes == 0)
            #expect(try journal.jobs().isEmpty)
            #expect(try journal.items(of: job.job.id).isEmpty)

            try journal.add(job, items: items)
            #expect(writes == 1)
            let reloaded = try open(directory)
            #expect(try reloaded.jobs() == [job])
            #expect(try reloaded.items(of: job.job.id) == items)
        }
    }

    @Test func jobsAreRepositionedInOneTransaction() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var jobs = try (1...3).map { try newJob(position: $0) }
            for job in jobs { try journal.add(job) }
            var expected = jobs
            for (index, position) in [3, 1, 2].enumerated() {
                expected[index].setQueuePosition(position)
                jobs[index].setQueuePosition(position)
                // Only the position is written.
                try jobs[index].move(to: .running, at: date(1))
            }
            var writes = 0
            journal.afterWrite = { writes += 1 }

            try journal.reposition(jobs)

            #expect(writes == 1)
            #expect(try journal.jobs() == [expected[1], expected[2], expected[0]])
        }
    }

    @Test func repositioningAJobThatWasNotAddedChangesNothing() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob(position: 1)
            try journal.add(job)
            let before = job
            job.setQueuePosition(2)
            let unknown = try newJob(position: 1)
            var written = false
            journal.afterWrite = { written = true }

            #expect(throws: JournalError.unknownJob(unknown.job.id)) { try journal.reposition([job, unknown]) }

            #expect(!written)
            #expect(try journal.jobs() == [before])
        }
    }

    @Test func aWriteThatIsStoppedBeforeItStartsChangesNothing() throws {
        struct Full: Error, Equatable {}
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            try journal.add(job)
            let before = job
            let item = try newItem(journal.makeItemID(), of: job)
            job.add(item)
            job.setQueuePosition(5)
            let other = try newJob(position: 2)
            var written = false
            journal.afterWrite = { written = true }
            journal.beforeWrite = { throw Full() }

            #expect(throws: Full()) { try journal.add(other) }
            #expect(throws: Full()) { try journal.save(job, items: [item]) }
            #expect(throws: Full()) { try journal.reposition([job]) }

            #expect(!written)
            #expect(try journal.jobs() == [before])
            #expect(try journal.items(of: job.job.id).isEmpty)

            // The journal still works.
            journal.beforeWrite = {}
            try journal.add(other)
            try journal.save(job, items: [item])
            job.setQueuePosition(6)
            try journal.reposition([job])
            #expect(try journal.jobs() == [other, job])
            #expect(try journal.items(of: job.job.id) == [item])
        }
    }

    @Test func aJobThatWasNotAddedCannotBeSaved() throws {
        try withDirectory { directory in
            let job = try newJob()
            #expect(throws: JournalError.unknownJob(job.job.id)) { try open(directory).save(job) }
        }
    }

    // MARK: Reload

    @Test func everyFieldSurvivesAReload() throws {
        try withDirectory { directory in
            let undecodable = FileName(raw: Data([0x61, 0xFF]))
            let path = try VFSPath.root.appending(undecodable)
            let archive = Location(fileSystem: .archive(container: try location("z.zip")), path: path)
            let changes = AttributeChanges(
                modified: Timestamp(seconds: -1, nanoseconds: 999_999_999, precision: .nanosecond, zoneKnown: true),
                permissions: 0o644, locked: true, tags: ["Röd"])
            let snapshot = Snapshot(size: .max, modified: changes.modified, etag: "\"e\"")

            let full = TransferJob(
                journalled: Job(
                    id: JobID(), spec: JobSpec(operation: .setAttributes(targets: [archive], changes: changes)),
                    priorityClass: .sync, queuePosition: 2, groupID: UUID(), state: .paused,
                    pauseReason: .destinationFull,
                    counters: JobCounters(
                        expansionComplete: true, itemsTotal: 1, itemsDone: 2, itemsFailed: 3, itemsSkipped: 4,
                        bytesTotal: .max, bytesDone: UInt64(Int64.max) + 1, pendingDecisions: 5),
                    createdAt: date(0.1), startedAt: date(1.7), finishedAt: date(1e9 / 3),
                    summary: JobSummary(
                        warned: 1, frequentErrors: [.init(error: .notFound(path), count: 2)], warnings: ["w"])),
                rememberedChoices: [.fileExists: .keepBoth, .typeMismatch: .stop],
                expansionFailure: ExpansionFailure(error: .notFound(path), isOnItem: true))
            let plain = try newJob(position: 1)

            let journal = try open(directory)
            try journal.add(full)
            try journal.add(plain)
            let fullItem = TransferItem(
                item: JobItem(
                    id: journal.makeItemID(), jobID: full.job.id, kind: .symlink, action: .setAttributes,
                    source: archive, destination: archive, size: .max, bytesDone: UInt64(Int64.max) + 1,
                    state: .needsDecision, lastError: .other(domain: "d", code: -1, message: "m"),
                    conflict: .init(kind: .remoteChanged, decision: .startOver), resultPath: path,
                    resultSnapshot: snapshot, wasServerSide: true, verification: .downgraded(reason: "r"),
                    warnings: ["a", "b"], previousAttributes: changes),
                parentItemID: 7, tempName: undecodable, sourceSnapshot: snapshot, step: .renamedToTemp, attempts: 3,
                removeSourceAfter: true, isDirectPartial: true, uploadID: "upload", wasInterrupted: true,
                distrustsPartialData: true)
            var bare = try newItem(journal.makeItemID(), of: plain).item
            bare.source = nil
            bare.destination = nil
            let bareItem = TransferItem(item: bare)
            let directories = [
                PendingDirectory(itemID: fullItem.item.id, source: archive, depth: 1)
            ]
            try journal.save(full, items: [fullItem], discovered: directories)
            try journal.save(plain, items: [bareItem])

            let reloaded = try open(directory)
            #expect(try reloaded.jobs() == [plain, full])
            #expect(try reloaded.items(of: full.job.id) == [fullItem])
            #expect(try reloaded.items(of: plain.job.id) == [bareItem])
            #expect(try reloaded.pendingDirectories(of: full.job.id) == directories)
            #expect(try reloaded.pendingDirectories(of: plain.job.id).isEmpty)

            // Names compare by their bytes only.
            let name = try #require(try reloaded.items(of: full.job.id).first?.tempName)
            #expect(name.display == undecodable.display)
        }
    }

    @Test func aSyncJobIsReadBackWithItsFolders() throws {
        try withDirectory { directory in
            let right = Location(fileSystem: .connection(UUID()), path: try VFSPath.root.appending("r"))
            let left = try location("a")
            let job = TransferJob(
                id: JobID(), spec: JobSpec(operation: .syncExecution(plan: SyncPlanID(), overrides: [])),
                queuePosition: 1, groupID: nil, createdAt: date(1), sync: SyncSpec(left: left, right: right))
            try open(directory).add(job)
            let read = try #require(try open(directory).jobs().first)
            #expect(read.job.syncFolders == [left, right])
            #expect(read.job == job.job)
            #expect(read == job)
        }
    }

    @Test func savingAJobAgainKeepsWhatChanged() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            try journal.add(job)
            var item = try newItem(journal.makeItemID(), of: job)
            job.add(item)
            try journal.save(job, items: [item])

            try job.move(to: .running, at: date(5))
            job.rememberedChoices[.fileExists] = .skip
            try job.update(&item) { $0.state = .running }
            item.step = .replacing
            item.attempts = 1
            try job.update(&item) {
                $0.state = .failed
                $0.lastError = .timedOut
            }
            job.finishExpansion()
            try journal.save(job, items: [item])

            #expect(try journal.jobs() == [job])
            #expect(try journal.items(of: job.job.id) == [item])
        }
    }

    @Test func aListedDirectoryIsReplacedByItsChildren() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            try journal.add(job)
            func discover() throws -> (TransferItem, PendingDirectory) {
                let item = try newItem(journal.makeItemID(), of: job)
                job.add(item)
                return (item, PendingDirectory(itemID: item.item.id, source: try location("d"), depth: 0))
            }
            let (top, topDirectory) = try discover()
            let (other, otherDirectory) = try discover()
            try journal.save(job, items: [top, other], discovered: [topDirectory, otherDirectory])
            var (child, childDirectory) = try discover()
            child.parentItemID = top.item.id
            childDirectory.depth = 1
            try journal.save(job, items: [child], listed: [top.item.id], discovered: [childDirectory])

            #expect(try journal.pendingDirectories(of: job.job.id) == [otherDirectory, childDirectory])
            #expect(try journal.items(of: job.job.id) == [top, other, child])
        }
    }

    @Test func severalDirectoriesAreListedInOneWrite() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            try journal.add(job)
            var items: [TransferItem] = []
            for _ in 0..<3 {
                let item = try newItem(journal.makeItemID(), of: job)
                job.add(item)
                items.append(item)
            }
            let directories = try items.map {
                PendingDirectory(itemID: $0.item.id, source: try location("d"), depth: 0)
            }
            try journal.save(job, items: items, discovered: directories)
            var writes = 0
            journal.afterWrite = { writes += 1 }
            try journal.save(job, listed: [items[0].item.id, items[2].item.id])
            #expect(writes == 1)
            #expect(try journal.pendingDirectories(of: job.job.id) == [directories[1]])
        }
    }

    @Test func itemsAreReadByState() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            var other = try newJob(position: 2)
            try journal.add(job)
            try journal.add(other)
            var items: [TransferItem] = []
            for state in [JobItem.State.failed, .done, .skipped, .failed, .pending] {
                var item = try newItem(journal.makeItemID(), of: job, state: state)
                item.parentItemID = items.first?.item.id
                job.add(item)
                items.append(item)
            }
            try journal.save(job, items: items)
            let foreign = try newItem(journal.makeItemID(), of: other, state: .failed)
            other.add(foreign)
            try journal.save(other, items: [foreign])

            #expect(try journal.items(of: job.job.id, in: [.failed]) == [items[0], items[3]])
            #expect(try journal.items(of: job.job.id, in: [.failed, .pending]) == [items[0], items[3], items[4]])
            let unfinished = try journal.parentsOfUnfinished(of: job.job.id)
            #expect(unfinished.count == 3)
            #expect(unfinished.count { $0.parent == nil && $0.hasFailed } == 1)
            #expect(unfinished.count { $0.parent == items[0].item.id && $0.hasFailed } == 1)
            #expect(unfinished.count { $0.parent == items[0].item.id && !$0.hasFailed } == 1)
        }
    }

    @Test func topLevelItemsAreCountedForTheirJobOnly() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            var job = try newJob()
            let other = try newJob(position: 2)
            try journal.add(job)
            try journal.add(other)
            #expect(try journal.topLevelItemCount(of: job.job.id) == 0)

            let top = try newItem(journal.makeItemID(), of: job)
            let second = try newItem(journal.makeItemID(), of: job, state: .failed)
            var child = try newItem(journal.makeItemID(), of: job)
            child.parentItemID = top.item.id
            for item in [top, second, child] { job.add(item) }
            try journal.save(job, items: [top, second, child])
            try journal.save(other, items: [try newItem(journal.makeItemID(), of: other)])

            #expect(try journal.topLevelItemCount(of: job.job.id) == 2)
            #expect(try journal.topLevelItemCount(of: other.job.id) == 1)
        }
    }

    @Test func theNamesOfTheRecordedChildrenOfADirectoryAreKnown() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let job = try newJob()
            let other = try newJob(position: 2)
            try journal.add(job)
            try journal.add(other)
            let top = try newItem(journal.makeItemID(), of: job)
            #expect(try journal.childNames(of: top.item.id).isEmpty)

            func child(of parent: TransferItem, in job: TransferJob) throws -> TransferItem {
                var item = try newItem(journal.makeItemID(), of: job)
                item.parentItemID = parent.item.id
                return item
            }
            let children = [try child(of: top, in: job), try child(of: top, in: job)]
            let grandchild = try child(of: children[0], in: job)
            let otherTop = try newItem(journal.makeItemID(), of: other)
            try journal.save(job, items: [top] + children + [grandchild])
            try journal.save(other, items: [otherTop, try child(of: otherTop, in: other)])

            let names = children.map { FileName(raw: Data("file \($0.item.id)".utf8)) }
            #expect(try journal.childNames(of: top.item.id) == Set(names))
        }
    }

    @Test func itemIDsIncreaseAndAreNotUsedAgain() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            #expect(journal.makeItemID() == 1)
            #expect(journal.makeItemID() == 2)
            let job = try newJob(state: .completed, finishedAt: date(0))
            try journal.add(job)
            try journal.save(job, items: [try newItem(2, of: job, state: .done)])

            let later = try open(directory) { date(8 * day) }
            #expect(later.makeItemID() == 3)
            try later.removeOldItems()
            try #require(try later.items(of: job.job.id).isEmpty)
            #expect(try open(directory).makeItemID() == 3)
        }
    }

    @Test func theNamesOfOneFolderComeInSteps() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let jobs = [try newJob(), try newJob(position: 2)]
            for job in jobs { try journal.add(job) }
            let folder = journal.makeItemID()
            var all: [TransferItem] = []
            // Of two jobs and two places, one after the other.
            for index in 0..<12 {
                var item = try newItem(journal.makeItemID(), of: jobs[index % 2], state: .done)
                if index % 3 == 0 { item.parentItemID = folder }
                all.append(item)
            }
            for (index, job) in jobs.enumerated() {
                try journal.save(job, items: all.indices.filter { $0 % 2 == index }.map { all[$0] })
            }

            for job in jobs.map(\.job.id) {
                for place in [nil, folder] {
                    let expected = all.filter { $0.item.jobID == job && $0.parentItemID == place }
                    #expect(expected.count >= 2)
                    let first = try journal.destinationNames(in: place, of: job, after: 0, limit: 1)
                    let rest = try journal.destinationNames(in: place, of: job, after: first[0].id, limit: 100)
                    #expect((first + rest).map(\.id) == expected.map(\.item.id))
                    #expect((first + rest).map(\.name) == expected.map(\.item.destination?.path.components.last))
                    #expect(
                        try journal.destinationNames(
                            in: place, of: job, after: try #require(rest.last).id, limit: 100
                        ).isEmpty)
                }
            }
        }
    }

    @Test func oneItemIsFoundByItsID() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let job = try newJob()
            let items = try (0..<3).map { _ in try newItem(journal.makeItemID(), of: job) }
            try journal.add(job, items: items)
            #expect(try journal.item(items[1].item.id) == items[1])
            #expect(try journal.item(99) == nil)
        }
    }

    // MARK: Opening

    @Test func thePreviousRunIsKnown() throws {
        try withDirectory { directory in
            // One clock: with a closure inside `#expect`, Swift 6.4.2 mixes up the closures of a test.
            var now = date(1)
            let first = try Journal(directory: directory, engineBuild: "1") { now }
            #expect(first.previousRun == nil)
            now = date(2)
            let second = try Journal(directory: directory, engineBuild: "2") { now }
            #expect(second.previousRun?.openedAt == date(1))
            #expect(second.previousRun?.endedCleanly == false)
            try second.markCleanShutdown()
            now = date(3)
            let third = try Journal(directory: directory, engineBuild: "2") { now }
            #expect(third.previousRun?.openedAt == date(2))
            #expect(third.previousRun?.endedCleanly == true)
            // Opening alone makes it unclean again.
            #expect(try open(directory).previousRun?.endedCleanly == false)
        }
    }

    @Test func aJournalOfANewerEngineIsRefusedAndLeftAsItWas() throws {
        try withDirectory { directory in
            _ = try open(directory)
            let observer = try observer(directory)
            try observer.execute("UPDATE meta SET schema_version = 5, clean_shutdown = 1, last_opened_at = 5.0")
            let before = try observer.run("SELECT * FROM meta")
            #expect(throws: JournalError.unknownSchema(version: 5)) { try open(directory) }
            #expect(try observer.run("SELECT * FROM meta") == before)
        }
    }

    @Test func theDirectoryIsForTheUserOnly() throws {
        try withDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            let journal = try open(directory)
            let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
            #expect(mode == 0o700)
            #expect(try journal.jobs().isEmpty)
        }
    }

    @Test func writesAreAheadOfTheFile() throws {
        try withDirectory { directory in
            _ = try open(directory)
            #expect(try observer(directory).run("PRAGMA journal_mode") == [[.text("wal")]])
        }
    }

    @Test func aLockOfAnEngineThatIsJustEndingIsWaitedFor() throws {
        try withDirectory { directory in
            _ = try open(directory)
            #expect(try observer(directory).run("PRAGMA busy_timeout") == [[.integer(5000)]])
        }
    }

    // MARK: Cut off

    /// What a crash during a write leaves: the write-ahead log up to some byte of the last transaction.
    @Test func aJournalCutOffAtAnyByteOfItsLastTransactionOpens() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("cut-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: source) }
        // Small pages: the transaction has fewer bytes to cut at, and more of its frames end inside a value.
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try observer(source).execute("PRAGMA page_size = 1024; VACUUM")
        let journal = try open(source)
        let file = source.appendingPathComponent(Journal.fileName)
        let log = source.appendingPathComponent(Journal.fileName + "-wal")

        var job = try newJob()
        try journal.add(job)
        var items: [TransferItem] = []
        for _ in 0..<3 {
            let item = try newItem(journal.makeItemID(), of: job)
            job.add(item)
            items.append(item)
        }
        let top = PendingDirectory(itemID: 1, source: try location("a"), depth: 0)
        try journal.save(job, items: items, discovered: [top])
        let before = Contents(jobs: [job], items: items, directories: [top])
        let start = try Data(contentsOf: log).count

        // One transaction that changes an item and the job, adds a child and replaces a directory.
        try job.update(&items[1]) { $0.state = .running }
        try job.update(&items[1]) {
            $0.state = .done
            $0.bytesDone = 10
        }
        let child = try newItem(journal.makeItemID(), of: job)
        job.add(child)
        items.append(child)
        let below = PendingDirectory(itemID: child.item.id, source: try location("a", "b"), depth: 1)
        try journal.save(job, items: [items[1], child], listed: [top.itemID], discovered: [below])
        let after = Contents(jobs: [job], items: items, directories: [below])

        let database = try Data(contentsOf: file)
        let whole = try Data(contentsOf: log)
        try #require(start < whole.count)
        let next = Atomic(start)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
                group.addTask {
                    // One directory for all, because making and deleting one takes longer than the check.
                    try withDirectory { directory in
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        let copy = directory.appendingPathComponent(Journal.fileName)
                        let copiedLog = directory.appendingPathComponent(Journal.fileName + "-wal")
                        while true {
                            let length = next.wrappingAdd(1, ordering: .relaxed).oldValue
                            guard length <= whole.count else { return }
                            try database.write(to: copy)
                            try whole.prefix(length).write(to: copiedLog)
                            let contents = try Contents(of: open(directory))
                            try #require(contents == (length == whole.count ? after : before), "cut at byte \(length)")
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    // MARK: Retention

    @Test func aThousandTerminalJobsAreKept() throws {
        try withDirectory { directory in
            let journal = try open(directory) { date(2000) }
            let terminal = JobState.allCases.filter(\.isTerminal)
            // Finished in another order than added.
            let jobs = try (0..<1003).map { index in
                try newJob(
                    state: terminal[index % terminal.count], position: index,
                    finishedAt: date(TimeInterval((index * 7) % 1003)))
            }
            for job in jobs { try journal.add(job) }
            let open = try JobState.allCases.filter { !$0.isTerminal }.map { try newJob(state: $0, position: 2000) }
            for job in open { try journal.add(job) }
            // The completed ones go first, whatever else is older.
            let oldest = Array(
                try jobs.filter { $0.job.state == .completed }
                    .sorted { try #require($0.job.finishedAt) < #require($1.job.finishedAt) }.prefix(3))
            for job in oldest {
                let item = try newItem(journal.makeItemID(), of: job, state: .failed)
                try journal.save(
                    job, items: [item],
                    discovered: [PendingDirectory(itemID: item.item.id, source: try location("a"), depth: 0)])
            }

            // Only its rows know the names of a file that has a temporary one.
            let item = try #require(try journal.items(of: oldest[0].job.id).first)
            var parked = try newItem(item.item.id, of: oldest[0], .rename, state: .failed)
            parked.step = .renamedToTemp
            try journal.save(oldest[0], items: [parked])
            #expect(Set(try journal.jobsOverLimit()) == Set(oldest.dropFirst().map(\.job.id)))
            try journal.save(oldest[0], items: [item])

            let removed = try journal.jobsOverLimit()
            #expect(Set(removed) == Set(oldest.map(\.job.id)))
            #expect(removed.count == 3)
            // Until they are removed, the caller can still find their partial data.
            for job in oldest { #expect(try journal.items(of: job.job.id).count == 1) }
            try journal.remove(removed)
            let kept = try journal.jobs()
            #expect(kept.count { $0.job.state.isTerminal } == 1000)
            #expect(Set(kept.map(\.job.id)) == Set((jobs + open).map(\.job.id)).subtracting(removed))
            for job in oldest {
                #expect(try journal.items(of: job.job.id).isEmpty)
                #expect(try journal.pendingDirectories(of: job.job.id).isEmpty)
            }
            #expect(try journal.jobsOverLimit().isEmpty)
        }
    }

    @Test func afterSevenDaysOnlyFailedItemsOfATerminalJobAreKept() throws {
        try withDirectory { directory in
            var now = date(0)
            let journal = try open(directory) { now }
            var jobs: [TransferJob] = []
            for state in JobState.allCases {
                let job = try newJob(state: state, finishedAt: state.isTerminal ? date(0) : nil)
                try journal.add(job)
                try journal.save(
                    job, items: try JobItem.State.allCases.map { try newItem(journal.makeItemID(), of: job, state: $0) }
                )
                jobs.append(job)
            }
            func states(of job: TransferJob) throws -> [JobItem.State] {
                try journal.items(of: job.job.id).map(\.item.state)
            }

            now = date(7 * day)
            try journal.removeOldItems()
            for job in jobs { #expect(try states(of: job) == JobItem.State.allCases) }

            now = date(7 * day + 1)
            try journal.removeOldItems()
            for job in jobs {
                // Retry needs the others at the top level (`Unit_Transfer_RecoveryJournal`).
                let isReduced = job.job.state == .completed || job.job.state == .cancelled
                #expect(try states(of: job) == (isReduced ? [.failed] : JobItem.State.allCases))
            }
            #expect(try journal.jobs() == jobs)
        }
    }

    // MARK: Failed items

    /// A failed item for each kind of data that a retry would go on with, and others that have none.
    private func leavePartialData(in journal: Journal, of job: TransferJob) throws -> (with: [JobItemID], all: Int) {
        var items: [TransferItem] = []
        func add(_ state: JobItem.State = .failed, _ change: (inout TransferItem) -> Void) throws {
            var item = try newItem(journal.makeItemID(), of: job, state: state)
            var details = ItemDetails(item)
            details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
            item.apply(details)
            change(&item)
            items.append(item)
        }
        let name = try VFSPath.root.appending("part").components[0]
        try add { $0.tempName = name }
        try add {
            $0.isDirectPartial = true
            $0.uploadID = "upload"
        }
        for step in [TransferItem.Step.replacing, .copied, .renamedToTemp, .published, .continuing] {
            try add { $0.step = step }
        }
        func decide(_ item: inout TransferItem, _ decision: ConflictDecision?) {
            var details = ItemDetails(item)
            details.conflict = decision.map { JobItem.ItemConflict(kind: .fileExists, decision: $0) }
            item.apply(details)
        }
        // No data, but leave to delete what is there.
        for decision in [ConflictDecision.replace, .replaceIfNewer, .replaceFolder, .startOver] {
            try add { decide(&$0, decision) }
        }
        var with = items.map(\.item.id)
        for decision in [nil, ConflictDecision.merge, .keepBoth, .skip] { try add { decide(&$0, decision) } }
        try add {
            decide(&$0, .merge)
            $0.step = .madeFolder
        }
        for state in JobItem.State.allCases where state != .failed {
            try add(state) {
                $0.tempName = name
                $0.isDirectPartial = true
                $0.uploadID = "upload"
                $0.step = .copied
                guard state == .needsDecision else { return }
                var details = ItemDetails($0)
                details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: nil)
                $0.apply(details)
            }
            if !state.isTerminal { with.append(items[items.count - 1].item.id) }
        }
        try journal.save(job, items: items)
        return (with, items.count)
    }

    @Test func unfinishedItemsWithPartialDataAreFoundAndForgetIt() throws {
        try withDirectory { directory in
            var expected: [JobItemID] = []
            do {
                let journal = try open(directory)
                for state in [JobState.failed, .running] {
                    let job = try newJob(state: state)
                    try journal.add(job)
                    expected += try leavePartialData(in: journal, of: job).with
                }
            }
            let journal = try open(directory)
            #expect(try journal.itemsWithPartialData().map(\.item.id).sorted() == expected)

            let before = try Contents(of: journal)
            let gone = Set(expected.dropLast(2))
            try journal.forgetPartialData(of: gone.sorted())
            #expect(try journal.itemsWithPartialData().map(\.item.id).sorted() == expected.suffix(2))
            var after = before
            for index in after.items.indices where gone.contains(after.items[index].item.id) {
                after.items[index].tempName = nil
                after.items[index].isDirectPartial = false
                after.items[index].uploadID = nil
                after.items[index].distrustsPartialData = false
                after.items[index].step = .none
                // Otherwise it would replace what somebody else has written. An open question stays.
                if after.items[index].item.state != .needsDecision {
                    var details = ItemDetails(after.items[index])
                    details.conflict = nil
                    after.items[index].apply(details)
                }
            }
            #expect(try Contents(of: journal) == after)
        }
    }

    @Test func partialDataIsFoundWithoutReadingAllItems() throws {
        try withDirectory { directory in
            _ = try open(directory)
            let plan = try observer(directory).run("EXPLAIN QUERY PLAN SELECT * \(Journal.withPartialData)")
                .compactMap { row -> String? in if case .text(let text)? = row.last { text } else { nil } }
            #expect(
                plan.contains { $0.contains("SEARCH items USING INDEX items_by_job_and_state (job_id=? AND state=?)") },
                "\(plan)")
            #expect(!plan.contains { $0.contains("SCAN items") }, "\(plan)")
        }
    }

    @Test func theItemsOfTheSummaryAreThoseThatItSaysSomethingOf() throws {
        try withDirectory { directory in
            let journal = try open(directory)
            let job = try newJob()
            try journal.add(job)
            var expected: [JobItemID] = []
            for state in JobItem.State.allCases {
                for (warnings, verification) in [
                    ([], .notRun), ([], .passed), (["a"], .notRun), ([], .downgraded(reason: "b")),
                ] as [([String], JobItem.Verification)] {
                    var item = try newItem(journal.makeItemID(), of: job)
                    var details = ItemDetails(item)
                    details.warnings = warnings
                    details.verification = verification
                    item.apply(details)
                    var other = job
                    if state != .pending {
                        if !JobItem.State.pending.nextStates.contains(state) {
                            try other.update(&item) { $0.state = .running }
                        }
                        try other.update(&item) { $0.state = state }
                    }
                    try journal.save(job, items: [item])
                    let isSilent = warnings.isEmpty && (verification == .notRun || verification == .passed)
                    if state == .failed || (state == .done || state == .skipped) && !isSilent {
                        expected.append(item.item.id)
                    }
                }
            }
            #expect(expected.count == 8)
            #expect(try journal.itemsOfSummary(of: job.job.id).map(\.item.id) == expected)
            #expect(try journal.itemsOfSummary(of: JobID()).isEmpty)
            #expect(try journal.job(job.job.id) == job)
            #expect(try journal.job(JobID()) == nil)
        }
    }

    // MARK: Secrets

    /// The words of security.md section 11.1.
    @Test(.tags(.security)) func noColumnIsForASecret() throws {
        let schema = (Journal.metaSchema + Journal.schema).lowercased()
        #expect(schema.contains("create table items"))
        for word in [
            "password", "passphrase", "one-time", "otp", "code", "keyboard", "interactive", "answer", "secret",
            "access_key", "session", "token", "signing", "signature", "presigned", "url", "authorization", "cookie",
            "askpass", "private", "credential", "header", "payload", "content",
        ] {
            #expect(!schema.contains(word), "\(word)")
        }
    }
}
