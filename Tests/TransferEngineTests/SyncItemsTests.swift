import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

extension TransferQueue {
    /// How the lister of the job stands, for a job in memory.
    fileprivate func lister(
        of job: JobID
    ) -> (isExpanded: Bool, fileSystems: Set<FileSystemID>, pending: Int)? {
        active[job].map { ($0.expansion != nil, $0.fileSystems, $0.pendingItems) }
    }

    fileprivate var running: [String] { runs.flatMap(\.items).map(\.name) }

    /// In one step, before the job can end again.
    fileprivate func retryAndTellSyncs(_ job: JobID) throws -> [JobID: SyncSpec] {
        try retryFailed(job)
        return unendedSyncs
    }
}

extension ActiveJob {
    fileprivate var isWaitingForRoom: Bool { expansion?.isWaitingForRoom == true }
}

/// Hands each folder of a sync to the lister, as a performer does that has compared it, and really copies the rest.
private struct CopyingPerformer: ItemPerformer {
    var excludes: EntryFilter
    var works = Watched<[TransferItem]>([])

    func exclusions(of sync: SyncSpec) -> EntryFilter? { excludes }

    func perform(_ work: ItemWork) async throws -> ItemDetails {
        works.update { $0.append(work.item) }
        if work.item.expectation != nil, work.item.item.kind == .directory { throw NeedsExpansion() }
        return try await DataPath().perform(work)
    }

    func removeMany(_ items: [TransferItem], on fileSystem: any FileSystem) async throws -> [JobItemID: VFSError] {
        try await DataPath().removeMany(items, on: fileSystem)
    }

    func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await DataPath().discard(item, on: destination)
    }

    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack { try await DataPath().takeBack(item, cycle, on: fileSystem) }
}

/// How the queue carries the items of a sync (transfers.md section 18.6). Whether an item may be carried out is for its
/// performer to say.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SyncItems: SchedulerFixtures {
    private let unknown = VFSError.unsupported(operation: "syncExecution")

    private func sides() throws -> SyncSpec {
        SyncSpec(left: try .at("from"), right: try .at("to", on: far), mode: .mirror, exclude: [".DS_Store"])
    }

    private func seen(_ kind: Entry.Kind = .file) -> SyncExpectation.Seen {
        SyncExpectation.Seen(
            kind: kind,
            snapshot: Snapshot(
                size: kind == .directory ? nil : 7,
                modified: Timestamp(seconds: 5, nanoseconds: 0, precision: .second, zoneKnown: true), etag: nil),
            contents: kind == .directory ? SyncPlanEntry.Contents(items: 2, bytes: 9) : nil,
            contentsDigest: kind == .directory ? .max : nil)
    }

    /// Runs alone.
    private func copied(_ name: String, from source: FileSystemID = .local) throws -> PlannedItem {
        var item = try file(name, from: source, to: far)
        item.expectation = SyncExpectation(source: seen(), other: nil)
        return item
    }

    private func folder(
        _ name: String, from source: String = "from", on origin: FileSystemID = .local, to target: String = "to",
        on destination: FileSystemID? = nil
    ) throws -> PlannedItem {
        PlannedItem(
            kind: .directory, action: .copy, source: try .at("\(source)/\(name)", on: origin),
            destination: try .at("\(target)/\(name)", on: destination ?? far),
            expectation: SyncExpectation(source: seen(.directory), other: nil))
    }

    /// Of `name` on the right side.
    private func deleted(
        _ name: String, kind: JobItem.Kind = .file, action: JobItem.Action = .delete
    ) throws -> PlannedItem {
        PlannedItem(
            kind: kind, action: action, source: try .at("to/\(name)", on: far), size: 1 << 20,
            expectation: SyncExpectation(
                source: seen(kind == .directory ? .directory : .file), other: nil,
                counterpart: try .at("from/\(name)")))
    }

    /// Knows sync, and hands each folder that has an expectation to the lister.
    private func performer(
        holds: Bool = false, leavesOut excluded: String = ".DS_Store",
        script: @escaping @Sendable (ItemWork) async throws -> Void = { _ in }
    ) -> FakePerformer {
        let performer = FakePerformer(holds: holds) { work in
            try await script(work)
            let item = work.item
            if item.expectation != nil, item.item.kind == .directory, item.item.action == .copy {
                throw NeedsExpansion()
            }
        }
        performer.excludes = { entry, _ in entry.name.display == excluded }
        return performer
    }

    private func waiting(_ planned: PlannedItem) -> TransferItem {
        TransferItem(
            item: JobItem(
                id: 1, jobID: JobID(), kind: planned.kind, action: planned.action, source: planned.source,
                destination: planned.destination, size: planned.size, bytesDone: 0, state: .pending, lastError: nil,
                conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
                warnings: [], previousAttributes: nil),
            expectation: planned.expectation)
    }

    private func names(_ performer: FakePerformer) -> [String] { performer.now.starts.map(\.name) }

    // MARK: 1. Submitting

    enum Refusal: CaseIterable, Sendable {
        case syncWithoutItems, itemsWithoutSync, performerWithoutExclusions, itemNotCompared
    }

    @Test(arguments: Refusal.allCases)
    func aSyncThatCannotBeCarriedIsRefused(_ refusal: Refusal) async throws {
        let performer = refusal == .performerWithoutExclusions ? FakePerformer() : performer()
        try await withQueue(performer: performer) { test in
            let items = try [copied("a"), deleted("b")]
            await #expect(throws: unknown) {
                switch refusal {
                case .syncWithoutItems: try await test.queue.submit(spec(.sync), sync: sides())
                case .itemsWithoutSync: try await test.queue.submit(spec(.sync), items: items)
                case .performerWithoutExclusions:
                    try await test.queue.submit(spec(.sync), items: items, sync: sides())
                case .itemNotCompared:
                    // `removeMany` would delete it without a second look.
                    var deletion = try deleted("c")
                    deletion.expectation = nil
                    try await test.queue.submit(spec(.sync), items: items + [deletion], sync: sides())
                }
            }
            #expect(try await test.queue.jobs().isEmpty)
            #expect(test.writes.value == 0)
            #expect(await test.queue.isEmpty)
            #expect(await test.queue.unendedSyncs.isEmpty)
            #expect(performer.now.starts.isEmpty)
            // The queue goes on.
            let next = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: next).state == .completed)
        }
    }

    /// An operation that makes its own items has none of a sync.
    @Test func aSyncIsRefusedForAnOperationWithItemsOfItsOwn() async throws {
        try await withQueue(performer: performer()) { test in
            await #expect(throws: unknown) {
                try await test.queue.submit(
                    JobSpec(operation: .makeDirectory(at: .at("new"))), sync: sides())
            }
            let jobs = try await test.queue.jobs()
            #expect(jobs.isEmpty)
        }
    }

    /// The operation alone changes nothing: no lister, and a deletion waits for nobody.
    @Test func theOperationWithoutASyncRunsAsBefore() async throws {
        let performer = performer(holds: true)
        try await withQueue(performer: performer) { test in
            let removal = PlannedItem(kind: .file, action: .delete, source: try .at("x", on: far), size: 1)
            let job = try await test.queue.submit(spec(.sync), items: [file("a", to: far), removal])
            await performer.started(2)
            #expect(names(performer).sorted() == ["a", "x"])
            #expect(await test.queue.lister(of: job)?.isExpanded == false)
            #expect(await test.queue.unendedSyncs.isEmpty)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.jobs().map(\.counters.expansionComplete) == [true])
        }
    }

    @Test func anItemWithAReasonIsSkippedFromTheStart() async throws {
        let performer = performer()
        try await withQueue(performer: performer) { test in
            var items = try [copied("a"), copied("b"), folder("c")]
            for index in 1...2 { items[index].skipReason = "containsExcluded" }
            let job = try await test.queue.submit(spec(.sync), items: items, sync: sides())
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsDone == 1 && end.counters.itemsSkipped == 2)
            #expect(end.summary?.warnings == ["containsExcluded"])
            #expect(names(performer) == ["a"])
            let rows = try await test.queue.items(of: job)
            #expect(rows.map(\.item.state) == [.done, .skipped, .skipped])
            #expect(rows.map(\.item.warnings) == [[], ["containsExcluded"], ["containsExcluded"]])
            #expect(rows.allSatisfy { $0.expectation == nil })
            #expect(await test.queue.isEmpty)
        }
    }

    // MARK: 2. The journal

    private func database(_ directory: URL) throws -> Database {
        try Database(path: directory.appendingPathComponent(Journal.fileName).path)
    }

    @Test func aJournalOfVersion3KeepsItsJobs() async throws {
        try await withJournalDirectory { directory in
            let held = FakePerformer(holds: true)
            var before: (jobs: [Job], items: [[TransferItem]]) = ([], [])
            try await withQueue(performer: held, directory: directory) { test in
                try await test.queue.submit(spec(), items: files(2))
                let paused = try await test.queue.submit(spec(.sync), items: files(1, "s"))
                try await test.queue.pause(paused)
                await held.started(2)
                before.jobs = try await test.queue.jobs()
                for job in before.jobs { before.items.append(try await test.queue.items(of: job.id)) }
                await test.queue.loseEngine()
            }
            // What version 4 has added goes.
            let old = try database(directory)
            try old.execute(
                """
                ALTER TABLE items DROP COLUMN expectation;
                ALTER TABLE job_specs DROP COLUMN sync;
                UPDATE meta SET schema_version = 3;
                """)
            old.close()

            let performer = performer()
            try await withQueue(
                performer: performer, directory: directory, restores: true, resumesInterruptedTransfers: false
            ) { test in
                let jobs = try await test.queue.jobs()
                #expect(jobs.map(\.id) == before.jobs.map(\.id))
                #expect(jobs.map(\.spec) == before.jobs.map(\.spec))
                #expect(jobs.map(\.counters) == before.jobs.map(\.counters))
                for (job, was) in zip(jobs, before.items) {
                    let items = try await test.queue.items(of: job.id)
                    #expect(items.map(\.item.source) == was.map(\.item.source))
                    #expect(items.allSatisfy { $0.expectation == nil && $0.item.state == .pending })
                    try await test.queue.resume(job.id)
                    #expect(try await test.end(of: job.id).state == .completed)
                }
                #expect(await test.queue.unendedSyncs.isEmpty)
                // It is written as one of this version.
                let sync = try await test.queue.submit(spec(.sync), items: [copied("new")], sync: sides())
                #expect(try await test.end(of: sync).state == .completed)
            }
            let new = try database(directory)
            defer { new.close() }
            #expect(try new.run("SELECT schema_version FROM meta") == [[.integer(4)]])
        }
    }

    @Test func aJournalOfALaterVersionIsLeftAlone() async throws {
        try await withJournalDirectory { directory in
            try Journal(directory: directory, engineBuild: "1").close()
            let newer = try database(directory)
            try newer.execute("UPDATE meta SET schema_version = 5")
            newer.close()
            #expect(throws: JournalError.unknownSchema(version: 5)) {
                try Journal(directory: directory, engineBuild: "1")
            }
        }
    }

    @Test func whatASyncNeedsSurvivesACrash() async throws {
        try await withJournalDirectory { directory in
            let held = performer(holds: true)
            let sync = try sides()
            var items = try [copied("a"), deleted("b"), deleted("c", kind: .directory)]
            items[2].expectation?.removal = [
                SyncExpectation.Removable(
                    names: [FileName(raw: Data([0xE9])), .part], kind: .symlink, snapshot: seen().snapshot)
            ]
            items[0].expectation?.other = seen()
            items[0].expectation?.source.linkTarget = "elsewhere"
            var job: JobID?
            try await withQueue(performer: held, directory: directory) { test in
                job = try await test.queue.submit(spec(.sync), items: items, sync: sync)
                await held.started(1)
                await test.queue.loseEngine()
            }
            let id = try #require(job)

            let performer = performer(holds: true)
            try await withQueue(performer: performer, directory: directory, restores: true) { test in
                #expect(await test.queue.unendedSyncs == [id: sync])
                let saved = try await test.queue.items(of: id)
                #expect(saved.map(\.expectation) == items.map(\.expectation))
                await performer.started(1)
                // What the performer is given is the same.
                #expect(performer.now.starts.map(\.item.expectation) == [items[0].expectation])
                performer.releaseAll()
                #expect(try await test.end(of: id).state == .completed)
                #expect(Set(names(performer)) == ["a", "b", "c"])
                #expect(await test.queue.unendedSyncs.isEmpty)
            }
        }
    }

    @Test func onlyAFailedItemKeepsItsExpectation() async throws {
        let performer = performer { work in
            switch work.item.name {
            case "skipped": throw ConflictOutcome.skip(warning: "changed")
            case "failed": throw VFSError.readOnly
            default: break
            }
        }
        try await withQueue(performer: performer) { test in
            let items = try ["done", "skipped", "failed"].map { try copied($0) }
            let job = try await test.queue.submit(spec(.sync), items: items, sync: sides())
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(
                try await test.queue.items(of: job).map(\.expectation) == [nil, nil, items[2].expectation])
        }
        let held = self.performer(holds: true)
        try await withQueue(performer: held) { test in
            let job = try await test.queue.submit(spec(.sync), items: [copied("a"), deleted("b")], sync: sides())
            await held.started(1)
            try await test.queue.cancel(job)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.cancelled, .cancelled])
            #expect(try await test.queue.items(of: job).allSatisfy { $0.expectation == nil })
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    /// The list of a removal is in the journal before the performer goes on.
    @Test func thePerformerCanSaveWhatItIsRemoving() async throws {
        let list = [
            SyncExpectation.Removable(names: [.part], kind: .file, snapshot: seen().snapshot)
        ]
        let performer = performer { work in
            var details = ItemDetails(work.item)
            details.expectation?.removal = list
            try await work.save(details)
            throw VFSError.readOnly
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [deleted("a", kind: .directory)], sync: sides())
            try await test.end(of: job)
            #expect(try await test.queue.items(of: job).map(\.expectation?.removal) == [list])
        }
    }

    // MARK: 3 and 4. Folders and the lister

    private func tree() -> [TreeNode] {
        [
            TreeNode(
                "from",
                .directory([
                    TreeNode(
                        "a",
                        .directory([
                            small("x"), small(".DS_Store"),
                            TreeNode("deep", .directory([small("y"), small(".DS_Store")])),
                        ])), small("z"),
                ]))
        ]
    }

    @Test func aFolderThatIsHandedOverIsCopiedAndItsSourceStays() async throws {
        let source = try await memory(tree(), listBatchSize: 1)
        let destination = try await memory([TreeNode("to", .directory([]))], id: far)
        let before = try await source.tree()
        let performer = CopyingPerformer { entry, _ in entry.name.display == ".DS_Store" }
        try await withQueue(sessions: FakeSessions([source, destination]), itemPerformer: performer) { test in
            let job = try await test.queue.submit(spec(.sync), items: [folder("a")], sync: sides())
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.expansionComplete)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.name) == ["a", "deep", "x", "y"] || items.map(\.name) == ["a", "x", "deep", "y"])
            #expect(items.allSatisfy { $0.item.action == .copy && !$0.removeSourceAfter && $0.expectation == nil })
            #expect(try await test.queue.directoriesToList(of: job).isEmpty)
            #expect(await test.queue.wait { $0.isEmpty })
        }
        #expect(try await source.tree() == before)
        #expect(
            try await destination.tree().keys.sorted() == ["to", "to/a", "to/a/deep", "to/a/deep/y", "to/a/x"])
        // First as one entry, then as any folder.
        #expect(performer.works.value.filter { $0.name == "a" }.map { $0.expectation == nil } == [false, true, true])
    }

    /// Only a folder with an expectation can be handed over, so a performer cannot go on asking for ever.
    @Test func aFolderIsHandedOverOnce() async throws {
        let performer = FakePerformer { work in
            if work.item.item.kind == .directory { throw NeedsExpansion() }
        }
        performer.excludes = { _, _ in false }
        let source = try await memory(tree())
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(spec(.sync), items: [folder("a")], sync: sides())
            #expect(try await test.end(of: job).state == .failed)
            #expect(names(performer) == ["a", "a"])
            #expect(
                try await test.queue.items(of: job).first?.item.lastError == .unsupported(operation: "rename"))
        }
    }

    /// The first engine is lost when it has listed `.DS_Store` and one more.
    @Test func theListerLeavesOutWhatIsExcludedAlsoAfterACrash() async throws {
        let never = Watched(false)
        let source = try await memory(tree(), listBatchSize: 1)
        let stuck = HookedFileSystem(
            wrapped: source, beforeBatch: { _, number in if number == 2 { await never.wait { $0 } } })
        try await withJournalDirectory { directory in
            var job: JobID?
            try await withQueue(
                sessions: FakeSessions([stuck]), performer: performer(), directory: directory
            ) { test in
                let id = try await test.queue.submit(spec(.sync), items: [folder("a")], sync: sides())
                job = id
                #expect(await test.queue.lister(of: id)?.isExpanded == true)
                #expect(await test.queue.lister(of: id)?.fileSystems == [.local, far])
                try await test.items(of: id) { $0.count == 2 }
                await test.queue.loseEngine()
            }
            let id = try #require(job)
            try await withQueue(
                sessions: FakeSessions([source]), performer: performer(), directory: directory, restores: true
            ) { test in
                #expect(await test.queue.lister(of: id)?.fileSystems == [.local, far])
                let end = try await test.end(of: id)
                #expect(end.state == .completed)
                #expect(try await test.queue.items(of: id).map(\.name).sorted() == ["a", "deep", "x", "y"])
            }
        }
    }

    // MARK: 5. A performer that does not know sync

    @Test(arguments: [true, false])
    func afterARestartAnUnknownSyncIsNotTouched(resumes: Bool) async throws {
        let never = Watched(false)
        let source = try await memory(tree(), listBatchSize: 1)
        let stuck = HookedFileSystem(
            wrapped: source, beforeBatch: { _, number in if number == 2 { await never.wait { $0 } } })
        try await withJournalDirectory { directory in
            let held = performer { work in
                // The folder is handed over, and its first child starts.
                if work.item.name == "z" { await Watched(false).wait { $0 } }
            }
            var job: JobID?
            try await withQueue(sessions: FakeSessions([stuck]), performer: held, directory: directory) { test in
                let id = try await test.queue.submit(
                    spec(.sync), items: [folder("a"), copied("z"), deleted("b")], sync: sides())
                job = id
                try await test.items(of: id) { $0.count == 4 }
                await test.queue.loseEngine()
            }
            let id = try #require(job)

            let asked = Watched(0)
            let sessions = FakeSessions([source], beforeBrowse: { _ in asked.update { $0 += 1 } })
            let ignorant = FakePerformer()
            try await withQueue(
                sessions: sessions, performer: ignorant, directory: directory, restores: true,
                resumesInterruptedTransfers: resumes
            ) { test in
                let end = try await test.end(of: id)
                #expect(end.state == .failed || end.state == .completedWithErrors)
                let items = try await test.queue.items(of: id).filter { $0.item.state != .done }
                #expect(items.count >= 3)
                #expect(items.allSatisfy { $0.item.state == .failed && $0.item.lastError == unknown })
                #expect(try await test.queue.items(of: id).count == 4)
                #expect(await test.queue.wait { $0.isEmpty })
                // Nor does Retry.
                await #expect(throws: unknown) { try await test.queue.retryFailed(id) }
                #expect(await test.queue.isEmpty)
                #expect(ignorant.now.starts.isEmpty && ignorant.now.removals.isEmpty && ignorant.now.discards.isEmpty)
                #expect(asked.value == 0)
                #expect(await test.queue.unendedSyncs.isEmpty)
            }

            // An engine that knows it can go on.
            let performer = performer()
            try await withQueue(
                sessions: FakeSessions([source]), performer: performer, directory: directory, restores: true
            ) { test in
                let end = try await test.retry(id)
                #expect(end.state == .completed)
                #expect(
                    try await test.queue.items(of: id).map(\.name).sorted() == ["a", "b", "deep", "x", "y", "z"])
                #expect(names(performer).last == "b")
            }
        }
    }

    // MARK: 6. Links

    /// Two folders go in opposite directions, and only one side has links. The side is asked, not the folder that is
    /// perhaps not made yet.
    @Test(arguments: [true, false])
    func eachDestinationIsAskedForLinks(startsWithLinks: Bool) async throws {
        var withoutLinks = Capabilities.inMemoryDefault
        withoutLinks.symlinks = false
        func side(_ root: String, _ name: String) -> [TreeNode] {
            let children = [TreeNode("link-\(name)", .symlink(target: "x")), small("f-\(name)")]
            return [TreeNode(root, .directory([TreeNode(name, .directory(children))]))]
        }
        let asked = Recorder<String>()
        let hook: @Sendable (VFSPath) async throws -> Void = { path in
            asked.append(path.components.map(\.display).joined(separator: "/"))
        }
        let local = HookedFileSystem(wrapped: try await memory(side("from", "up")), beforeCapabilities: hook)
        let remote = HookedFileSystem(
            wrapped: try await memory(side("to", "down"), id: far).view(capabilities: withoutLinks),
            beforeCapabilities: hook)
        try await withQueue(sessions: FakeSessions([local, remote]), performer: performer()) { test in
            let up = try folder("up")
            let down = try folder("down", from: "to", on: far, to: "from", on: .local)
            let job = try await test.queue.submit(
                spec(.sync), items: startsWithLinks ? [down, up] : [up, down], sync: sides())
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.names(.skipped, of: job) == ["link-up"])
            let skipped = try await test.queue.items(of: job).filter { $0.item.state == .skipped }
            #expect(skipped.map(\.item.warnings) == [["symlinkSkipped"]])
            let done = try await test.queue.names(.done, of: job)
            #expect(done.sorted() == ["down", "f-down", "f-up", "link-down", "up"])
            #expect(asked.values.sorted() == ["from", "to"])
        }
    }

    @Test func onlyAJobWithASyncUsesBothSides() throws {
        let job = TransferJob(
            id: JobID(), spec: try spec(.sync), queuePosition: 1, groupID: nil, createdAt: Date(),
            sync: SyncSpec(left: try .at("a"), right: try .at("b", on: far)))
        #expect(Expansion.fileSystems(of: job) == [.local, far])
        let plain = TransferJob(
            id: JobID(), spec: try spec(.sync), queuePosition: 1, groupID: nil, createdAt: Date())
        #expect(Expansion.fileSystems(of: plain).isEmpty)
    }

    // MARK: 7 and 8. Lanes

    @Test func deletionsOfASyncArePerformedOneByOneInOneRun() async throws {
        let performer = performer()
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, canRemoveMany: true)
            let items = try (0..<5).map { try deleted("d\($0)") }
            #expect(
                items.allSatisfy {
                    !waiting($0).isRemovalOfOneEntry && waiting($0).isSyncDeletion
                })
            let job = try await test.queue.submit(spec(.sync), items: items, sync: sides())
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.removals.isEmpty)
            #expect(names(performer) == ["d0", "d1", "d2", "d3", "d4"])
            #expect(performer.now.starts.allSatisfy { $0.item.expectation?.counterpart != nil })
            // A batch, whatever the sizes.
            #expect(test.sessions.usage(of: far).total == 1)

            let plain = items.map { PlannedItem(kind: .file, action: .delete, source: $0.source) }
            try await test.end(of: test.queue.submit(spec(), items: plain))
            #expect(performer.now.removals.map(\.items.count) == [5])
        }
    }

    @Test func theCounterpartIsLookedAtWithTheBrowseSession() async throws {
        let lane = Lane(waiting(try deleted("a")))
        #expect(lane.source == far && lane.destination == nil && lane.counterpart == .local)
        #expect(lane.fileSystems == [far, .local])
        #expect(lane.transferFileSystems == [far])

        let seen = Recorder<(source: FileSystemID?, counterpart: FileSystemID?, sync: SyncSpec?)>()
        let browsed = Recorder<FileSystemID>()
        let performer = performer { seen.append(($0.source?.id, $0.counterpart?.id, $0.sync)) }
        let sessions = FakeSessions(beforeBrowse: { browsed.append($0) })
        try await withQueue(sessions: sessions, performer: performer) { test in
            // The left side is a connection too, and is lost.
            var item = try deleted("a")
            item.expectation?.counterpart = try .at("from/a", on: further)
            let sync = SyncSpec(left: try .at("from", on: further), right: try .at("to", on: far))
            sessions.setStatus(of: further, isConnected: false)
            let job = try await test.queue.submit(spec(.sync), items: [item], sync: sync)
            for _ in 0..<20 { await Task.yield() }
            #expect(performer.now.starts.isEmpty)
            // No transfer slot is needed there.
            await test.setConnected(true, further, slots: 0)
            #expect(try await test.end(of: job).state == .completed)
            #expect(seen.values.map(\.source) == [far])
            #expect(seen.values.map(\.counterpart) == [further])
            #expect(seen.values.map(\.sync) == [sync])
            #expect(browsed.values == [further])
            #expect(sessions.usage(of: further).total == 0)
            #expect(sessions.usage(of: far).total == 1)
        }
    }

    // MARK: 9. Deletions wait

    enum Outcome: CaseIterable, Sendable { case done, failed, skipped }

    @Test(arguments: Outcome.allCases)
    func deletionsWaitUntilTheLastOtherItemHasEnded(as outcome: Outcome) async throws {
        let mayEnd = Watched(false)
        let performer = performer { work in
            guard work.item.name == "last" else { return }
            await mayEnd.wait { $0 }
            switch outcome {
            case .done: break
            case .failed: throw VFSError.readOnly
            case .skipped: throw ConflictOutcome.skip(warning: "changed")
            }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync),
                items: [deleted("x"), copied("first"), deleted("y", kind: .directory, action: .trash), copied("last")],
                sync: sides())
            try await test.items(of: job) { $0[1].item.state == .done }
            // Free slots and connections do not matter.
            await test.queue.sessionsChanged()
            #expect(await test.queue.running == ["last"])
            #expect(try await test.queue.names(.pending, of: job) == ["x", "y"])
            mayEnd.update { $0 = true }
            let end = try await test.end(of: job)
            #expect(end.state == (outcome == .failed ? .completedWithErrors : .completed))
            #expect(Set(names(performer).prefix(2)) == ["first", "last"])
            #expect(Set(names(performer).suffix(2)) == ["x", "y"])
            #expect(await test.queue.isEmpty)
        }
    }

    /// Also for the children of a folder that the lister still has to find.
    @Test func deletionsWaitForTheLister() async throws {
        let mayList = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory(tree(), listBatchSize: 1),
            beforeBatch: { _, number in if number == 2 { await mayList.wait { $0 } } })
        let performer = performer()
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [folder("a"), deleted("gone")], sync: sides())
            try await test.items(of: job) {
                $0.contains { $0.parentItemID != nil && $0.item.state == .awaitingChildren }
            }
            #expect(!names(performer).contains("gone"))
            mayList.update { $0 = true }
            #expect(try await test.end(of: job).state == .completed)
            #expect(names(performer).last == "gone")
        }
    }

    /// The folder that cannot be listed fails, and the lister of another one gives up.
    @Test func deletionsRunWhenTheListerHasFailed() async throws {
        let source = HookedFileSystem(
            wrapped: try await memory(tree()), beforeBatch: { _, _ in throw VFSError.readOnly })
        let performer = performer()
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [folder("a"), deleted("gone")], sync: sides())
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(try await test.queue.names(.failed, of: job) == ["a"])
            #expect(names(performer).last == "gone")
        }
    }

    @Test(arguments: [true, false])
    func deletionsWaitAlsoAfterACrash(copyIsDone: Bool) async throws {
        try await withJournalDirectory { directory in
            let held = performer(holds: true)
            var job: JobID?
            try await withQueue(performer: held, directory: directory) { test in
                let id = try await test.queue.submit(
                    spec(.sync), items: [deleted("gone"), copied("a")], sync: sides())
                job = id
                await held.started(1)
                if copyIsDone {
                    held.release(held.now.starts[0].id)
                    await held.started(2)
                }
                await test.queue.loseEngine()
            }
            let id = try #require(job)
            let performer = performer(holds: true)
            try await withQueue(performer: performer, directory: directory, restores: true) { test in
                await performer.started(1)
                #expect(names(performer) == [copyIsDone ? "gone" : "a"])
                #expect(await test.queue.running.count == 1)
                performer.releaseAll()
                let end = try await test.end(of: id)
                #expect(end.state == .completed)
                #expect(names(performer).last == "gone")
            }
        }
    }

    /// Between the full disk and the resume only the deletions are left, and then the copy is back.
    @Test func deletionsWaitAgainForWhatHadFoundTheDiskFull() async throws {
        let isFull = Watched(true)
        let mayEnd = Watched(false)
        let performer = performer { work in
            guard work.item.name == "a" else { return }
            if isFull.value { throw VFSError.insufficientSpace }
            await mayEnd.wait { $0 }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [deleted("gone"), copied("a")], sync: sides())
            await test.changes.wait { $0.last?.state == .paused }
            isFull.update { $0 = false }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            try await test.queue.resume(job)
            await performer.started(2)
            #expect(names(performer) == ["a", "a"])
            #expect(await test.queue.running.count == 1)
            mayEnd.update { $0 = true }
            #expect(try await test.end(of: job).state == .completed)
            #expect(names(performer) == ["a", "a", "gone"])
        }
    }

    @Test func moreDeletionsThanTheListerHasRoomForDoNotStopIt() async throws {
        let count = Expansion.pauseAbove + 1
        let source = try await memory(tree())
        let performer = performer()
        let isStuck = Watched(false)
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let gone = try (0..<count).map { try deleted("gone\($0)") }
            let job = try await test.queue.submit(spec(.sync), items: gone + [folder("a")], sync: sides())
            // The folder has perhaps started, and is listed.
            #expect(try #require(await test.queue.lister(of: job)).pending < 10)
            // The listing saves something, or waits for room that never comes.
            let isOver = await test.queue.wait {
                let waits = $0.active[job]?.isWaitingForRoom == true
                if waits { isStuck.update { $0 = true } }
                return waits || $0.active[job]?.job.job.counters.expansionComplete != false
            }
            try #require(isOver && !isStuck.value, "the lister waits for the deletions")
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsDone == count + 4)
            #expect(names(performer).prefix(5).contains { $0.hasPrefix("gone") } == false)
        }
    }

    /// A deletion that could run with the connections that are there does not keep the job from saying that it waits.
    @Test func heldDeletionsDoNotHideThatTheJobWaitsForAConnection() async throws {
        let performer = performer()
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, isConnected: false)
            let here = PlannedItem(
                kind: .file, action: .trash, source: try .at("from/here"),
                expectation: SyncExpectation(source: seen(), other: nil))
            let first = PlannedItem(
                kind: .file, action: .copy, source: try .at("from/f"), destination: try .at("from/g"), size: 1 << 20,
                expectation: SyncExpectation(source: seen(), other: nil))
            let job = try await test.queue.submit(
                spec(.sync), items: [first, here, copied("a")], sync: sides())
            await test.changes.wait { $0.last?.state == .waitingForConnection }
            #expect(names(performer) == ["f"])
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
            #expect(names(performer) == ["f", "a", "here"])
        }
    }

    // MARK: 10. Siblings

    private struct Answer: Sendable, Equatable {
        var ignoringCase: Bool
        var ignoringForm: Bool
    }

    @Test func onlyItemsForOneFolderCollide() async throws {
        let answers = Watched<[String: Answer]>([:])
        let performer = performer { work in
            let answer = Answer(
                ignoringCase: try await work.collidesWithSibling(true),
                ignoringForm: try await work.collidesWithSibling(false))
            answers.update { $0[work.item.name] = answer }
        }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let places = [
                "a/readme.txt", "b/README.txt", "b/readme.txt", "c/caf\u{E9}", "C/cafe\u{301}", "C/caf\u{E9}",
            ]
            var items = try places.enumerated().map { index, place in
                var item = try copied("s\(index)")
                item.destination = try .at("to/\(place)", on: far)
                return item
            }
            // The same path on the other side.
            var other = try copied("s6")
            other.destination = try .at("to/a/README.txt")
            items.append(other)
            let job = try await test.queue.submit(spec(.sync), items: items, sync: sides())
            #expect(try await test.end(of: job).state == .completed)
            let none = Answer(ignoringCase: false, ignoringForm: false)
            #expect(
                answers.value == [
                    "s0": none, "s1": none, "s2": Answer(ignoringCase: true, ignoringForm: false), "s3": none,
                    "s4": Answer(ignoringCase: true, ignoringForm: false),
                    "s5": Answer(ignoringCase: true, ignoringForm: true), "s6": none,
                ])
        }
    }

    // MARK: 11. Retry

    @Test(arguments: [true, false])
    func aFailedItemIsLookedAtAgain(restarts: Bool) async throws {
        let isBroken = Watched(true)
        let performer = performer { work in
            if isBroken.value, ["a", "gone"].contains(work.item.name) { throw VFSError.readOnly }
        }
        let items = try [copied("a"), copied("b"), deleted("gone"), deleted("other")]
        try await withQueues(restarts: restarts, performer: performer) { test in
            let job = try await test.queue.submit(spec(.sync), items: items, sync: sides())
            #expect(try await test.end(of: job).state == .completedWithErrors)
            return job
        } second: { test, job in
            #expect(await test.queue.unendedSyncs.isEmpty)
            let starts = performer.now.starts.count
            isBroken.update { $0 = false }
            let sync = try sides()
            let end = try await test.end(of: job) {
                let syncs = try await test.queue.retryAndTellSyncs(job)
                #expect(syncs == [job: sync])
            }
            #expect(end.state == .completed)
            // The deletion waits for the copy again.
            let again = performer.now.starts.dropFirst(starts)
            #expect(again.map(\.name) == ["a", "gone"])
            #expect(again.map(\.item.expectation) == [items[0].expectation, items[2].expectation])
            #expect(await test.queue.unendedSyncs.isEmpty)
        }
    }

    /// The listing fails, or the folder itself.
    @Test(arguments: [true, false], [true, false])
    func aFolderThatWasHandedOverIsListedAgain(listingFails: Bool, restarts: Bool) async throws {
        let isBroken = Watched(true)
        let source = HookedFileSystem(
            wrapped: try await memory(tree(), listBatchSize: 1),
            beforeBatch: { _, number in if listingFails, isBroken.value, number == 1 { throw VFSError.readOnly } })
        let performer = performer { work in
            guard work.item.name == "a", work.item.expectation == nil, isBroken.value else { return }
            // Such an error keeps a folder that the lister has refused from Retry.
            if !listingFails { throw VFSError.nameInvalid("a") }
        }
        try await withQueues(
            restarts: restarts, sessions: FakeSessions([source]), performer: performer
        ) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [folder("a"), deleted("gone")], sync: sides())
            try await test.end(of: job)
            let folder = try await test.queue.items(of: job)[0]
            #expect(folder.item.state == .failed && folder.expectation == nil)
            return job
        } second: { test, job in
            isBroken.update { $0 = false }
            #expect(try await test.retry(job).state == .completed)
            let items = try await test.queue.items(of: job)
            // Without what is excluded, and nothing twice.
            #expect(items.map(\.name).sorted() == ["a", "deep", "gone", "x", "y"])
            #expect(items.allSatisfy { !$0.removeSourceAfter })
            #expect(names(performer).count { $0 == "gone" } == 1)
        }
    }

    /// The folder fails, and so does the deletion. After Retry the deletion waits for the lister.
    @Test func deletionsWaitForAFolderThatIsListedAgain() async throws {
        let isBroken = Watched(true)
        let source = HookedFileSystem(
            wrapped: try await memory(tree()),
            beforeBatch: { _, _ in if isBroken.value { throw VFSError.readOnly } })
        let performer = performer { work in
            if work.item.name == "gone", isBroken.value { throw VFSError.readOnly }
        }
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(
                spec(.sync), items: [deleted("gone"), folder("a")], sync: sides())
            #expect(try await test.end(of: job).state == .failed)
            isBroken.update { $0 = false }
            #expect(try await test.retry(job).state == .completed)
            #expect(names(performer).last == "gone")
            #expect(names(performer).count { $0 == "gone" } == 2)
        }
    }
}
