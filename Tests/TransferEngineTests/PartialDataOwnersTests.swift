import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = ItemCopy.chunkSize
/// What the first job copies, and another file of the same size.
private let own = bytes(600_000, seed: 1)
private let other = bytes(600_000, seed: 2)
/// The bytes of a copy that broke off.
private let partial = own.prefix(2 * chunk)
private let failure = VFSError.other(domain: "PartialDataOwnersTests", code: 1, message: "")

/// How somebody else comes to write where the failed item has its partial data.
private enum Interference: CaseIterable, Sendable {
    case sameName, partName, folderAbove
}

/// A folder tree here, and a server on which writing fails as long as `error` is set.
private struct Scene {
    let near = InMemoryFileSystem()
    let server: InMemoryFileSystem
    /// Of the third chunk.
    let error = Watched<VFSError?>(failure)
    var recordedNear: RecordingFileSystem
    var recorded: RecordingFileSystem

    init(far: FileSystemID, publishes: Bool = false) async throws {
        server = InMemoryFileSystem(
            id: far,
            capabilities: capabilities {
                $0.trash = false
                $0.sinkPublishesAtomically = publishes
            }, partSize: 64 * 1024)
        try await near.make([
            "one": .directory, "one/X": .file(own), "two": .directory, "two/X": .file(other),
            "two/.X.cfmpart": .file(Data(other.prefix(chunk))), "two/box": .directory,
            "two/box/.X.cfmpart": .file(Data(other.prefix(chunk))),
        ])
        try await server.make(["to": .directory, "to/box": .directory])
        recordedNear = RecordingFileSystem(near)
        recorded = RecordingFileSystem(
            HookedFileSystem(
                wrapped: server,
                beforeWrite: { [error] written in if written >= 2 * chunk, let error = error.value { throw error } }))
    }

    var sessions: FakeSessions { FakeSessions([recordedNear, recorded]) }

    func copy(_ source: String, to folder: String = "to", policy: ConflictPolicy = .ask) throws -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at(source))],
                destinationDirectory: try .at(folder, on: server.id)), conflictPolicy: policy)
    }

    func move(_ source: String) throws -> JobSpec {
        JobSpec(
            operation: .move(
                sources: [SourceRef(location: try .at(source))], destinationDirectory: try .at("to", on: server.id)))
    }

    /// Another job writes, and agrees to replace what it finds. It ends without a problem.
    func interfere(_ interference: Interference, in test: TestQueue, folder: String) async throws {
        let asked = test.conflicts.value.count
        let (id, decision): (JobID, ConflictDecision?) =
            switch interference {
            case .sameName: (try await test.queue.submit(copy("two/X", to: folder)), .startOver)
            case .partName:
                (try await test.queue.submit(copy("two/.X.cfmpart", to: folder, policy: .overwrite)), nil)
            case .folderAbove: (try await test.queue.submit(copy("two/box")), .replaceFolder)
            }
        if let decision {
            try await test.answer(test.conflicts(asked + 1)[asked], decision)
        }
        #expect(try await test.ended(id).job.state == .completed)
    }
}

/// transfers.md section 13: Retry goes on from partial data only if it is still the item's own.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_PartialDataOwners: SchedulerFixtures {
    /// The error that the first job fails with has gone when this returns.
    private func fail(_ spec: JobSpec, _ scene: Scene, in test: TestQueue) async throws -> JobID {
        let ended = try await test.ended(test.queue.submit(spec))
        #expect(ended.job.state == .failed)
        #expect(ended.items.count == 1 && ended.items[0].reliesOnDestination)
        scene.error.update { $0 = nil }
        return ended.job.id
    }

    /// Retry asks, and nothing at the destination has changed until the user skips the item.
    private func retryAsks(
        _ job: JobID, _ kind: ConflictKind, _ scene: Scene, in test: TestQueue,
        isPaused: Bool = false,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = try await (scene.near.tree(), scene.server.tree())
        let upload = try await scene.server.resumableWriteOffset(path("to/X"))
        let item = try #require(await test.queue.items(of: job).first, sourceLocation: sourceLocation)
        #expect(!item.reliesOnDestination, sourceLocation: sourceLocation)
        let asked = test.conflicts.value.count
        if isPaused { try await test.queue.resume(job) } else { try await test.queue.retryFailed(job) }
        let question = try #require(await test.conflicts(asked + 1).last, sourceLocation: sourceLocation)
        #expect(question.jobID == job && question.kind == kind, sourceLocation: sourceLocation)
        #expect(try await scene.server.tree() == before.1, sourceLocation: sourceLocation)
        try await test.answer(question, .skip)
        #expect(await test.queue.wait { $0.isEmpty }, sourceLocation: sourceLocation)
        #expect(try await scene.server.tree() == before.1, sourceLocation: sourceLocation)
        #expect(try await scene.near.tree() == before.0, sourceLocation: sourceLocation)
        #expect(
            try await scene.server.resumableWriteOffset(path("to/X")) == upload, sourceLocation: sourceLocation)
    }

    // MARK: (a) Nobody else was there

    @Test(arguments: [false, true], [false, true])
    func retryGoesOnFromItsOwnData(restarts: Bool, publishes: Bool) async throws {
        let scene = try await Scene(far: far, publishes: publishes)
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let id = try await fail(scene.copy("one/X"), scene, in: test)
            // Beside it, so it has nothing to do with it.
            #expect(
                try await test.ended(test.queue.submit(scene.copy("two/box/.X.cfmpart", to: "to/box"))).job.state
                    == .completed)
            #expect(try await test.queue.items(of: id)[0].reliesOnDestination)
            return id
        } second: { test, id in
            let end = try await test.retry(id)
            #expect(end.state == .completed)
            #expect(test.conflicts.value.isEmpty)
        }
        #expect(try await scene.server.content("to/X") == own)
        #expect(try await scene.server.names(in: "to").sorted() == ["X", "box"])
        let last = try #require(scene.recorded.calls(.openWrite).last)
        guard case .resume(let offset) = last.mode else {
            Issue.record("started over: \(last)")
            return
        }
        #expect(offset > 0)
    }

    /// The finish of the folder comes after the child has failed, and leaves its data alone.
    @Test(arguments: [false, true])
    func aChildKeepsItsDataWhenItsFolderIsFinished(restarts: Bool) async throws {
        let scene = try await Scene(far: far)
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let ended = try await test.ended(test.queue.submit(scene.copy("one")))
            #expect(ended.items.map(\.item.state) == [.done, .failed])
            scene.error.update { $0 = nil }
            return ended.job.id
        } second: { test, id in
            let end = try await test.retry(id)
            #expect(end.state == .completed)
        }
        #expect(try await scene.server.tree("to/one") == ["X": .file(own)])
        #expect(scene.recorded.calls(.openWrite).last?.mode == .resume(at: UInt64(partial.count)))
    }

    // MARK: (b), (c) Somebody else was

    @Test(arguments: Interference.allCases, [false, true])
    private func retryLeavesWhatAnotherJobHasWritten(_ interference: Interference, restarts: Bool) async throws {
        let scene = try await Scene(far: far)
        let folder = interference == .folderAbove ? "to/box" : "to"
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let id = try await fail(scene.copy("one/X", to: folder), scene, in: test)
            #expect(try await scene.server.content("\(folder)/.X.cfmpart") == partial)
            return id
        } second: { test, id in
            try await scene.interfere(interference, in: test, folder: folder)
            try await retryAsks(id, interference == .sameName ? .fileExists : .partialExists, scene, in: test)
        }
    }

    /// The journal has it before the other item starts. If it cannot, that item does not start.
    @Test func withoutTheJournalNobodyElseWritesThere() async throws {
        let scene = try await Scene(far: far)
        try await withQueue(sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let id = try await fail(scene.copy("one/X"), scene, in: test)
            let before = try await scene.server.tree()
            let calls = scene.recorded.calls.count
            let writes = Watched(0)
            await test.queue.beforeEachWrite { [diskFull] in
                writes.update { $0 += 1 }
                // After the new job.
                if writes.value == 2 { throw diskFull }
            }
            _ = try await test.queue.submit(
                JobSpec(operation: .fetchToCache(source: .at("two/X"), purpose: .preview)),
                items: [
                    PlannedItem(
                        kind: .file, action: .copy, source: .at("two/X"), destination: .at("to/X", on: far),
                        size: UInt64(other.count))
                ])
            await #expect(throws: diskFull) { try await test.queue.retryFailed(id) }
            #expect(scene.recorded.calls.count == calls)
            #expect(try await scene.server.tree() == before)
            #expect(try await test.queue.items(of: id)[0].tempName?.display == ".X.cfmpart")
        }
    }

    // MARK: (d) A move whose copy is in place

    @Test(arguments: [false, true])
    func theSourceOfAMoveStaysWhenItsCopyWasReplaced(restarts: Bool) async throws {
        var scene = try await Scene(far: far)
        scene.error.update { $0 = nil }
        let isDenied = Watched(true)
        scene.recordedNear.before = { call in
            if call.operation == .remove, isDenied.value { throw VFSError.permissionDenied(call.paths[0]) }
        }
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { [scene] test in
            let id = try await fail(scene.move("one/X"), scene, in: test)
            #expect(try await test.queue.items(of: id)[0].step == .copied)
            isDenied.update { $0 = false }
            return id
        } second: { [scene] test, id in
            let replacing = try await test.queue.submit(scene.copy("two/X", policy: .overwrite))
            #expect(try await test.ended(replacing).job.state == .completed)
            #expect(try await scene.server.content("to/X") == other)

            #expect(try await !test.queue.items(of: id)[0].reliesOnDestination)
            try await test.queue.retryFailed(id)
            let question = try await test.conflicts(1)[0]
            #expect(question.kind == .fileExists)
            #expect(try await scene.near.content("one/X") == own)
            #expect(try await scene.server.content("to/X") == other)
            let end = try await test.end(of: id) { try await test.answer(question, .replace) }
            #expect(end.state == .completed)
        }
        #expect(try await scene.near.content("one/X") == nil)
        #expect(try await scene.server.content("to/X") == own)
    }

    // MARK: (e) An upload to the final name

    /// The other job has published its file, or has failed too and left the parts of its own upload. The uploads of both
    /// have an id, so nobody is asked about one.
    @Test(arguments: [false, true], [false, true])
    func anotherUploadToTheSameNameStays(restarts: Bool, isPublished: Bool) async throws {
        let scene = try await Scene(far: far, publishes: true)
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let id = try await fail(scene.copy("one/X"), scene, in: test)
            #expect(try await test.queue.items(of: id)[0].isDirectPartial)
            return id
        } second: { test, id in
            let key = try path("to/X")
            let first = try #require(await test.queue.items(of: id)[0].uploadID)
            if !isPublished { scene.error.update { $0 = failure } }
            let second = try await test.ended(test.queue.submit(scene.copy("two/X")))
            #expect(second.job.state == (isPublished ? .completed : .failed))
            #expect(test.conflicts.value.isEmpty)
            #expect(try await scene.server.resumableWriteOffset(key, uploadID: first) != nil)
            scene.error.update { $0 = nil }

            if isPublished {
                try await retryAsks(id, .fileExists, scene, in: test)
                #expect(try await scene.server.content("to/X") == other)
            } else {
                let upload = try #require(second.items[0].uploadID)
                #expect(try await test.retry(id).state == .completed)
                #expect(test.conflicts.value.isEmpty)
                #expect(try await scene.server.content("to/X") == own)
                #expect(try await scene.server.resumableWriteOffset(key, uploadID: upload) != nil)
            }
        }
    }

    /// The id of an upload goes with the data that it names: a clean-up that is done forgets both.
    @Test func aCleanUpForgetsTheUploadIdWithItsData() async throws {
        let performer = FakePerformer(
            holds: true,
            script: { work in
                var details = ItemDetails(work.item)
                details.isDirectPartial = true
                details.uploadID = "upload"
                try await work.save(details)
            })
        try await withQueue(performer: performer) { test in
            var planned = try file("a")
            planned.action = .moveByRename
            let job = try await test.queue.submit(spec(), items: [planned])
            // The start and what the script saves.
            await test.writes.wait { $0 >= 3 }
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(try await test.item(of: job, in: .paused).uploadID == "upload")
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(performer.now.discards.count == 1)
            let item = try await test.item(of: job, in: .cancelled)
            #expect(!item.isDirectPartial && item.uploadID == nil)
        }
    }

    // MARK: (f) A cancel before the item starts

    /// Its own data is deleted, as by any cancel.
    @Test(arguments: [false, true], [false, true])
    func aCancelOfARetriedItemDeletesOnlyItsOwnData(restarts: Bool, isOwn: Bool) async throws {
        let scene = try await Scene(far: far)
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            try await fail(scene.copy("one/X"), scene, in: test)
        } second: { test, id in
            if !isOwn { try await scene.interfere(.partName, in: test, folder: "to") }
            let before = try await scene.server.tree()
            #expect(before["to/.X.cfmpart"] != nil)
            // So that nothing can start.
            await test.setConnected(false, far)
            try await test.queue.retryAndCancel(id)
            #expect(try await test.queue.items(of: id).map(\.item.state) == [.cancelled])
            await test.setConnected(true, far)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(try await scene.server.tree() == (isOwn ? before.filter { $0.key != "to/.X.cfmpart" } : before))
        }
    }

    /// While a retried item waits, nobody else gets its destination.
    @Test func aRetriedItemHasItsClaimBeforeItStarts() async throws {
        let scene = try await Scene(far: far)
        try await withQueue(sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let id = try await fail(scene.copy("one/X"), scene, in: test)
            await test.setConnected(false, far)
            try await test.queue.retryFailed(id)
            #expect(await test.queue.claims.count == 3)
            #expect(await test.queue.partialData?.isEmpty == true)
            let end = try await test.end(of: id) { await test.setConnected(true, far) }
            #expect(end.state == .completed)
        }
        #expect(try await scene.server.content("to/X") == own)
    }

    // MARK: (g) A full disk

    @Test(arguments: [Interference.sameName, .partName], [false, true])
    private func afterAFullDiskTheSameHolds(_ interference: Interference, restarts: Bool) async throws {
        var scene = try await Scene(far: far)
        scene.error.update { $0 = .insufficientSpace }
        let isDenied = Watched(true)
        scene.recorded.before = { call in
            if call.operation == .remove, isDenied.value { throw VFSError.permissionDenied(call.paths[0]) }
        }
        try await withQueues(
            restarts: restarts, endsAtRest: false, sessions: scene.sessions, itemPerformer: DataPath(),
            first: { [scene] test in
                let id = try await test.queue.submit(scene.copy("one/X"))
                await test.changes.wait { $0.contains { $0.state == .paused } }
                #expect(try await test.queue.items(of: id)[0].tempName?.display == ".X.cfmpart")
                #expect(try await scene.server.content("to/.X.cfmpart") == partial)
                scene.error.update { $0 = nil }
                isDenied.update { $0 = false }
                return id
            },
            second: { [scene] test, id in
                try await scene.interfereWhilePaused(interference, in: test)
                try await retryAsks(
                    id, interference == .sameName ? .fileExists : .partialExists, scene, in: test, isPaused: true)
            })
    }

    // MARK: A decision without data

    /// The item failed before it wrote anything. What the user agreed to replace is not there any more.
    @Test(arguments: [false, true])
    func aDecisionToReplaceIsNotForWhatAnotherJobHasWritten(restarts: Bool) async throws {
        var scene = try await Scene(far: far)
        try await scene.server.make(["to/X": .file(Data("shown".utf8))])
        let isDenied = Watched(true)
        scene.recordedNear.before = { call in
            guard call.operation == .openRead, isDenied.value, call.paths[0].components.first?.display == "one" else {
                return
            }
            throw VFSError.permissionDenied(call.paths[0])
        }
        scene.error.update { $0 = nil }
        try await withQueues(restarts: restarts, sessions: scene.sessions, itemPerformer: DataPath()) { [scene] test in
            let id = try await test.queue.submit(scene.copy("one/X"))
            let question = try await test.conflicts(1)[0]
            let end = try await test.end(of: id) { try await test.answer(question, .replace) }
            #expect(end.state == .failed)
            let item = try await test.queue.items(of: id)[0]
            #expect(item.item.conflict?.decision == .replace && !item.reliesOnDestination)
            isDenied.update { $0 = false }
            return id
        } second: { [scene] test, id in
            let replacing = try await test.queue.submit(scene.copy("two/X", policy: .overwrite))
            #expect(try await test.ended(replacing).job.state == .completed)
            try await retryAsks(id, .fileExists, scene, in: test)
            #expect(try await scene.server.content("to/X") == other)
        }
    }

    // MARK: (h) A paused job of an earlier queue

    /// The item waited for another attempt, or was still running when the earlier queue ended. Who wants its names waits
    /// for it, and nobody replaces the folder that it is in.
    @Test(arguments: [nil] + Interference.allCases, [JobItem.State.retryWait, .running])
    private func aPausedJobOfAnEarlierQueueKeepsItsData(
        _ interference: Interference?, state: JobItem.State
    ) async throws {
        let scene = try await Scene(far: far)
        scene.error.update { $0 = .timedOut }
        let folder = interference == .folderAbove ? "to/box" : "to"
        try await withJournalDirectory { directory in
            var job = JobID()
            try await withQueue(
                sessions: scene.sessions, itemPerformer: DataPath(), directory: directory
            ) { test in
                job = try await test.queue.submit(scene.copy("one/X", to: folder))
                try await test.items(of: job) { $0.map(\.item.state) == [.retryWait] }
                #expect(await test.queue.wait { $0.runs.isEmpty })
                try await test.queue.pause(job)
                #expect(try await test.queue.items(of: job)[0].reliesOnDestination)
                #expect(try await scene.server.content("\(folder)/.X.cfmpart") == partial)
                try await test.queue.shutDown()
            }
            if state == .running {
                let journal = try Journal(directory: directory, engineBuild: "1", systemBootedAt: .distantPast)
                var recorded = try #require(try journal.job(job))
                var item = try journal.items(of: job)[0]
                try recorded.update(&item) { $0.state = .running }
                try journal.save(recorded, items: [item])
                try journal.markCleanShutdown()
            }
            scene.error.update { $0 = nil }
            try await withQueue(
                sessions: scene.sessions, itemPerformer: DataPath(), directory: directory, restores: true
            ) { test in
                var second: JobID?
                switch interference {
                case nil: break
                case .sameName: second = try await test.queue.submit(scene.copy("two/X", policy: .overwrite))
                case .partName: second = try await test.queue.submit(scene.copy("two/.X.cfmpart", policy: .overwrite))
                case .folderAbove:
                    let id = try await test.queue.submit(scene.copy("two/box"))
                    try await test.answer(test.conflicts(1)[0], .replaceFolder)
                    #expect(try await test.end(of: id).state == .failed)
                    #expect(try await test.queue.items(of: id)[0].item.lastError == .replacedIsInUse)
                }
                if let second { try await test.items(of: second) { $0.map(\.item.state) == [.pending] } }
                #expect(try await scene.server.content("\(folder)/.X.cfmpart") == partial)
                try await test.queue.resume(job)
                #expect(try await test.end(of: job).state == .completed)
                #expect(scene.recorded.calls(.openWrite).contains { $0.mode == .resume(at: UInt64(partial.count)) })
                if let second { #expect(try await test.end(of: second).state == .completed) }
                #expect(try await scene.server.content("\(folder)/X") == (interference == .sameName ? other : own))
            }
        }
    }

    // MARK: The memory

    @Test func itemsAreFoundAtAboveAndBelowTheirData() throws {
        func item(_ id: JobItemID, _ text: String, _ change: (inout TransferItem) -> Void) throws -> TransferItem {
            var item = runningItem(from: try .at("source"), to: try .at(text, on: far), id: id)
            change(&item)
            return item
        }
        var owners = PartialDataOwners()
        owners.add(try item(1, "a/b/X") { $0.tempName = .part })
        owners.add(try item(2, "a/Y") { $0.step = .copied })
        owners.add(try item(3, "a/Z") { $0.isDirectPartial = true })
        owners.add(try item(4, "a/none") { _ in })
        owners.add(try item(5, "a/folder") { $0.step = .madeFolder })
        for (text, expected) in [
            ("a/b/X", [1]), ("a/b/.X.cfmpart", [1]), ("a/b/.X.cfmold", [1]), ("a/b/X/below", [1]), ("A/B/x", [1]),
            ("a/b", [1]), ("a", [1, 2, 3]), ("", [1, 2, 3]), ("a/b/Y", []), ("a/none", []), ("a/folder", []),
            ("a/Y", [2]), ("a/Z", [3]),
        ] as [(String, Set<JobItemID>)] {
            #expect(owners.touched(by: [ClaimKey(try .at(text, on: far))]) == expected, "\(text)")
            #expect(owners.touched(by: [ClaimKey(try .at(text, on: further))]).isEmpty)
        }
        owners.remove(1)
        #expect(owners.touched(by: [ClaimKey(try .at("a", on: far))]) == [2, 3])
        owners.remove(2)
        owners.remove(3)
        owners.remove(3)
        #expect(owners.isEmpty)
    }
}

extension Scene {
    /// As `interfere`, with a paused job that stays in memory.
    fileprivate func interfereWhilePaused(_ interference: Interference, in test: TestQueue) async throws {
        let isSameName = interference == .sameName
        let id = try await test.queue.submit(
            isSameName ? copy("two/X") : copy("two/.X.cfmpart", policy: .overwrite))
        if isSameName { try await test.answer(test.conflicts(1)[0], .startOver) }
        #expect(try await test.end(of: id).state == .completed)
    }
}
