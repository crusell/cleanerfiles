import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// What the queue and the performer of an item agree on: saved details, items of single entries, bulk removal.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SchedulerItems: SchedulerFixtures {
    // MARK: Details

    /// Every field differs from that of a new item.
    private func details(of item: TransferItem, _ name: String = "part") throws -> ItemDetails {
        var details = ItemDetails(item)
        details.tempName = FileName(raw: Data(name.utf8))
        details.step = .copied
        details.sourceSnapshot = Snapshot(size: 5, modified: nil, etag: "e")
        details.resultPath = try VFSPath.root.appending("moved")
        details.wasServerSide = true
        details.previousAttributes = AttributeChanges(permissions: 0o600)
        details.warnings = ["attributesDropped"]
        return details
    }

    @Test func theJournalHasTheDetailsWhenSaveReturns() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let seen = Recorder<TransferItem>()
        let performer = FakePerformer { work in
            for name in ["first", "second"] {
                try await work.save(details(of: work.item, name))
                if let items = try await queue.value?.items(of: work.item.item.jobID) { seen.append(items[0]) }
            }
        }
        try await withQueue(performer: performer) { test in
            queue.update { $0 = test.queue }
            let job = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: job).state == .completed)
            let start = try #require(performer.now.starts.first).item
            #expect(
                try seen.values.map(ItemDetails.init) == [details(of: start, "first"), details(of: start, "second")])
            #expect(seen.values.allSatisfy { $0.item.state == .running })
        }
    }

    @Test func saveAfterACancelThrowsAndChangesNothing() async throws {
        let errors = Recorder<any Error>()
        let performer = FakePerformer { work in
            try await work.save(details(of: work.item, "before"))
            // Until the task is cancelled.
            await Watched(0).wait { _ in false }
            do {
                try await work.save(details(of: work.item, "after"))
            } catch {
                errors.append(error)
                throw error
            }
        }
        try await withQueue(performer: performer) { test in
            // A delete leaves no partial data: a save for a cancelled copy is recorded, for its clean-up.
            var planned = try file("a")
            planned.action = .delete
            planned.destination = nil
            let job = try await test.queue.submit(spec(), items: [planned])
            try await test.items(of: job) { $0[0].tempName != nil }
            try await test.queue.cancel(job)
            let (items, writes) = try await (test.queue.items(of: job), test.writes.value)
            await performer.wait { $0.starts.count == 1 && $0.inFlight == 0 }
            #expect(errors.values.count == 1 && errors.values.first is CancellationError)
            #expect(items.map(\.tempName?.display) == ["before"])
            #expect(items.map(\.item.state) == [.cancelled])
            #expect(try await test.queue.items(of: job) == items)
            #expect(test.writes.value == writes)
        }
    }

    @Test func aRefusedSaveHaltsTheQueueAndThrows() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let errors = Recorder<DatabaseError?>()
        let performer = FakePerformer { work in
            await queue.value?.beforeEachWrite { throw diskFull }
            for _ in 0..<2 {
                do { try await work.save(details(of: work.item)) } catch { errors.append(error as? DatabaseError) }
                // The second one finds the queue halted.
                await queue.value?.beforeEachWrite {}
            }
        }
        try await withQueue(performer: performer) { test in
            queue.update { $0 = test.queue }
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.wait { $0.starts.count == 1 && $0.inFlight == 0 }
            #expect(errors.values == [diskFull, diskFull])
            let items = try await test.queue.items(of: job)
            #expect(items == performer.now.starts.map(\.item))
            #expect(await test.queue.currentItem(items[0].item.id) == items[0])
            await #expect(throws: diskFull) { try await test.queue.submit(spec(), items: files(1)) }
        }
    }

    @Test func theReturnedDetailsAreSavedTogetherWithTheEnd() async throws {
        let performer = FakePerformer(details: { (try? details(of: $0.item)) ?? ItemDetails($0.item) })
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2, size: 10))
            #expect(try await test.end(of: job).state == .completed)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.item.state) == [.done, .done])
            for item in items { #expect(try ItemDetails(item) == details(of: item)) }
            // The new job, the start and the end of the batch.
            #expect(test.writes.value == 3)
        }
    }

    @Test func theDetailsSavedLastStayWhenTheItemFailsOrIsPaused() async throws {
        let performer = FakePerformer { work in
            // What was saved before the pause is there when the item starts again.
            guard work.item.tempName == nil else { return }
            try await work.save(details(of: work.item))
            if work.item.name == "bad" { throw VFSError.readOnly }
            await Watched(0).wait { _ in false }
            throw CancellationError()
        }
        try await withQueue(performer: performer) { test in
            let failed = try await test.queue.submit(spec(), items: [file("bad")])
            #expect(try await test.end(of: failed).state == .failed)
            var item = try #require(try await test.queue.items(of: failed).first)
            #expect(try ItemDetails(item) == details(of: item))
            #expect(item.item.lastError == .readOnly)

            let job = try await test.queue.submit(spec(), items: [file("good")])
            try await test.items(of: job) { $0[0].tempName != nil }
            try await test.queue.pause(job)
            await test.passPauseLimit()
            item = try await test.item(of: job, in: .paused)
            #expect(try ItemDetails(item) == details(of: item))
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(try performer.now.starts.last.map { ItemDetails($0.item) } == details(of: item))
        }
    }

    // MARK: Single entries

    @Test func aSingleEntryOperationMakesItsOwnItems() throws {
        let (a, b) = (try Location.at("in/a", on: far), try Location.at("in/b", on: far))
        let directory = try Location.at("in", on: far)
        let names = a.path.components + b.path.components
        let snapshot = Snapshot(size: 1, modified: nil, etag: nil)
        let table: [(JobSpec.Operation, [PlannedItem])] = [
            (.makeDirectory(at: a), [PlannedItem(kind: .directory, action: .makeDirectory, destination: a)]),
            (.createFile(at: a), [PlannedItem(kind: .file, action: .createFile, destination: a)]),
            (
                .createSymlink(links: [SymlinkSpec(at: a, target: "x"), SymlinkSpec(at: b, target: "../y")]),
                [a, b].map { PlannedItem(kind: .symlink, action: .createSymlink, destination: $0) }
            ),
            (
                .setAttributes(targets: [a, b], changes: AttributeChanges(permissions: 0o600)),
                [a, b].map { PlannedItem(kind: .file, action: .setAttributes, source: $0) }
            ),
            (
                .renameBatch(directory: directory, renames: [RenamePair(from: names[1], to: names[3])]),
                [PlannedItem(kind: .file, action: .rename, source: a, destination: b)]
            ),
            (.createSymlink(links: []), []),
            (
                .uploadEditedFile(cachedFile: "/in a/ö", destination: a, baseline: snapshot, ifRemoteChanged: .ask),
                [PlannedItem(kind: .file, action: .copy, source: try .at("in a/ö"), destination: a)]
            ),
        ]
        for (operation, items) in table { #expect(try operation.plannedItems == items, "\(operation)") }

        let others: [JobSpec.Operation] = [
            .copy(sources: [], destinationDirectory: a), .move(sources: [], destinationDirectory: a),
            .delete(targets: [a]), .trash(targets: [a]), .syncExecution(plan: UUID(), overrides: []),
            .fetchToCache(source: a, purpose: .preview),
        ]
        for operation in others { #expect(try operation.plannedItems == nil, "\(operation)") }
    }

    @Test func aSingleEntryJobRunsWithItsSpecAndItsFileSystem() async throws {
        let seen = Recorder<(JobSpec, FileSystemID?, FileSystemID?)>()
        let performer = FakePerformer { seen.append(($0.spec, $0.source?.id, $0.destination?.id)) }
        try await withQueue(performer: performer) { test in
            let specs = [
                JobSpec(operation: .makeDirectory(at: try .at("new", on: far))),
                JobSpec(operation: .setAttributes(targets: [try .at("x")], changes: AttributeChanges(locked: true))),
            ]
            for spec in specs {
                let end = try await test.end(of: test.queue.submit(spec))
                #expect(end.state == .completed)
                #expect(end.counters.expansionComplete && end.counters.itemsDone == 1)
            }
            #expect(seen.values.map(\.0) == specs)
            #expect(seen.values.map(\.1) == [nil, .local])
            #expect(seen.values.map(\.2) == [far, nil])
        }
    }

    @Test func aRenameToAnImpossibleNameIsRefused() async throws {
        try await withQueue { test in
            let directory = try Location.at("in", on: far)
            let pair = RenamePair(from: FileName(raw: Data("a".utf8)), to: FileName(raw: Data("b/c".utf8)))
            await #expect(throws: VFSError.nameInvalid("b/c")) {
                try await test.queue.submit(
                    JobSpec(operation: .renameBatch(directory: directory, renames: [pair])))
            }
            #expect(try await test.queue.jobs().isEmpty)
            #expect(test.writes.value == 0)
        }
    }

    @Test func aNewFolderNeedsNoTransferSlot() async throws {
        let browsed = Recorder<FileSystemID>()
        let performer = FakePerformer(holds: true)
        let sessions = FakeSessions(beforeBrowse: { browsed.append($0) })
        sessions.setStatus(of: far, slots: 1)
        try await withQueue(sessions: sessions, performer: performer) { test in
            let copy = try await test.queue.submit(spec(), items: files(3, to: far))
            await performer.started(1)
            let folder = try await test.queue.submit(JobSpec(operation: .makeDirectory(at: .at("new", on: far))))
            await performer.started(2)
            #expect(performer.now.starts.last?.name == "new")
            #expect(sessions.usage(of: far) == FakeSessions.Usage(open: 1, most: 1, total: 1))
            #expect(browsed.values == [far])

            // It does not count as a run that keeps the interactive item from the slot.
            let interactive = try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far))
            #expect(await test.queue.stopping == ["f0"])
            performer.releaseAll()
            for job in [copy, folder, interactive] { #expect(try await test.end(of: job).state == .completed) }
            // Its end has given back no slot that it did not have.
            #expect(sessions.usage(of: far).most == 1)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aNewFolderNeedsAGlobalSlotAndItsConnection() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let copy = try await test.queue.submit(spec(), items: files(1))
            let folder = try await test.queue.submit(JobSpec(operation: .makeDirectory(at: .at("new", on: far))))
            await test.performer.started(1)
            #expect(try await test.state(of: folder) == .queued)
            await test.setConnected(false, far)
            test.performer.releaseAll()
            try await test.end(of: copy)
            #expect(try await test.state(of: folder) == .queued)
            #expect(test.performer.now.starts.count == 1)
            await test.setConnected(true, far)
            #expect(try await test.end(of: folder).state == .completed)
        }
    }

    // MARK: Bulk removal

    private func deletions(_ count: Int) throws -> [PlannedItem] {
        try files(count, from: far).map {
            PlannedItem(kind: $0.kind, action: .delete, source: $0.source, size: $0.size)
        }
    }

    private func bulkSessions(
        _ fileSystems: [any FileSystem] = [], beforeOpen: @escaping @Sendable (FileSystemID) async -> Void = { _ in }
    ) -> FakeSessions {
        let sessions = FakeSessions(fileSystems, beforeOpen: beforeOpen)
        sessions.setStatus(of: far, canRemoveMany: true)
        return sessions
    }

    @Test func manyDeletesAreFewCallsAndEachItemHasItsOwnResult() async throws {
        let error = VFSError.permissionDenied(try Location.at("x").path)
        let bad: Set = ["f3", "f1700"]
        let performer = FakePerformer(removeMany: { items in
            Dictionary(uniqueKeysWithValues: items.filter { bad.contains($0.name) }.map { ($0.item.id, error) })
        })
        try await withQueue(sessions: bulkSessions(), performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: deletions(2500))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(performer.now.removals.map(\.items.count).sorted() == [500, 1000, 1000])
            #expect(performer.now.removals.allSatisfy { $0.fileSystem == far })
            #expect(performer.now.starts.isEmpty)
            let items = try await test.queue.items(of: job)
            #expect(Set(performer.now.removals.flatMap(\.items).map(\.item.id)) == Set(items.map(\.item.id)))
            #expect(Set(items.filter { $0.item.state == .failed }.map(\.name)) == bad)
            #expect(items.allSatisfy { $0.item.lastError == (bad.contains($0.name) ? error : nil) })
            #expect(items.count { $0.item.state == .done } == 2498)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aCallThatThrowsFailsAllOfItsItemsAndNoOthers() async throws {
        let performer = FakePerformer(removeMany: { items in
            if items[0].name == "f0" { throw VFSError.readOnly }
            return [:]
        })
        try await withQueue(sessions: bulkSessions(), performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: deletions(1200))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            let items = try await test.queue.items(of: job)
            #expect(items.prefix(1000).allSatisfy { $0.item.state == .failed && $0.item.lastError == .readOnly })
            #expect(items.dropFirst(1000).allSatisfy { $0.item.state == .done })
        }
    }

    @Test func aCallThatLosesTheConnectionIsRepeatedLater() async throws {
        let sessions = bulkSessions()
        let calls = Watched(0)
        let performer = FakePerformer(removeMany: { _ in
            calls.update { $0 += 1 }
            guard calls.value == 1 else { return [:] }
            sessions.setStatus(of: far, isConnected: false, canRemoveMany: true)
            throw VFSError.connectionLost
        })
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: deletions(3))
            try await test.items(of: job) { $0.allSatisfy { $0.item.state == .waitingForConnection } }
            sessions.setStatus(of: far, canRemoveMany: true)
            await test.queue.sessionsChanged()
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.removals.map(\.items.count) == [3, 3])
        }
    }

    /// `early`: the pause comes before the call, else in the middle of it.
    @Test(arguments: [true, false])
    func aStoppedRemovalLeavesAllItemsToDo(early: Bool) async throws {
        let mayOpen = Watched(!early)
        let isOpening = Watched(false)
        let sessions = bulkSessions(beforeOpen: { _ in
            isOpening.update { $0 = true }
            await mayOpen.wait { $0 }
        })
        let hasPaused = Watched(false)
        let performer = FakePerformer(removeMany: { _ in
            if hasPaused.value { return [:] }
            await Watched(0).wait { _ in false }
            throw CancellationError()
        })
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: deletions(3))
            if early { await isOpening.wait { $0 } } else { await performer.wait { $0.removals.count == 1 } }
            try await test.queue.pause(job)
            if early { mayOpen.update { $0 = true } } else { await test.passPauseLimit() }
            try await test.items(of: job) { $0.allSatisfy { $0.item.state == .paused } }
            #expect(performer.now.removals.count == (early ? 0 : 1))
            #expect(sessions.usage(of: far).open == 0)

            hasPaused.update { $0 = true }
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.removals.last?.items.count == 3)
        }
    }

    @Test func directoriesAreStillRemovedOneByOneAfterTheirChildren() async throws {
        let tree = [TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y"), small("z")]))]))]
        let performer = FakePerformer()
        let sessions = bulkSessions([try await memory(tree, id: far)])
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [.at("a", on: far)])))
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.name) == ["b", "a"])
            #expect(performer.now.removals.flatMap(\.items).map(\.name).sorted() == ["x", "y", "z"])
        }
    }
}
