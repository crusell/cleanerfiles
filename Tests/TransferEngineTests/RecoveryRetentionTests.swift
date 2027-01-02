import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = ItemCopy.chunkSize
private let own = bytes(600_000, seed: 1)
private let other = bytes(600_000, seed: 2)
private let foreign = Data("foreign".utf8)
private let partial = Data(own.prefix(2 * chunk))
private let failure = VFSError.other(domain: "RecoveryRetentionTests", code: 1, message: "")
private let week: Duration = .seconds(7 * 24 * 60 * 60)

extension TransferQueue {
    fileprivate func change(_ job: JobID, _ body: (inout TransferItem) -> Void) throws {
        guard let row = try journal.job(job), var item = try items(of: job).first else {
            throw JournalError.unknownJob(job)
        }
        body(&item)
        try journal.save(row, items: [item])
    }

    fileprivate func isListing(_ job: JobID) -> Bool { active[job]?.lister != nil }

    /// Jobs that end now. Only their rows, without items.
    fileprivate func addFailedJobs(_ count: Int) throws {
        let date = clock.date()
        let spec = JobSpec(operation: .makeDirectory(at: try .at("new")))
        let none = JobCounters(
            expansionComplete: true, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
            bytesDone: 0, pendingDecisions: 0)
        for _ in 0..<count {
            try journal.add(
                TransferJob(
                    journalled: Job(
                        id: JobID(), spec: spec, priorityClass: .user, queuePosition: 1, groupID: nil, state: .failed,
                        pauseReason: nil, counters: none, createdAt: date, startedAt: nil, finishedAt: date,
                        summary: nil),
                    rememberedChoices: [:], expansionFailure: nil))
        }
    }

    fileprivate func jobIDs() throws -> Set<JobID> { Set(try journal.jobs().map(\.job.id)) }
}

/// A server where the third chunk of a copy fails or waits as long as the test says so.
private struct Scene {
    enum Mode: Sendable { case passes, waits, fails }

    let near = InMemoryFileSystem()
    let server: InMemoryFileSystem
    let mode = Watched(Mode.fails)
    let waiting = Watched(0)
    var recorded: RecordingFileSystem

    init(far: FileSystemID) async throws {
        server = InMemoryFileSystem(id: far)
        try await near.make([
            "one": .directory, "one/X": .file(own), "two": .directory, "two/X": .file(other), "three": .directory,
            "three/Y": .file(own), "small": .file(foreign), "box": .directory, "box/x": .file(foreign),
        ])
        try await server.make(["to": .directory])
        recorded = RecordingFileSystem(
            HookedFileSystem(
                wrapped: server,
                beforeWrite: { [mode, waiting] written in
                    guard written >= 2 * chunk, mode.value != .passes else { return }
                    if mode.value == .fails { throw failure }
                    waiting.update { $0 += 1 }
                    await mode.wait { $0 != .waits }
                    try Task.checkCancellation()
                }))
    }

    var sessions: FakeSessions { FakeSessions([near, recorded]) }

    func job(_ source: String) throws -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at(source))],
                destinationDirectory: try .at("to", on: server.id)))
    }

    /// The calls that the marker folder of the lister costs.
    func markerCalls(of jobs: JobID...) -> Int {
        let markers = Set(jobs.map { "to/\(FolderMarker.name(for: $0).display)" })
        return recorded.calls.count { call in call.paths.contains { markers.contains($0.text) } }
    }
}

/// What the queue removes from the journal, and from the destinations, when a job has ended.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RecoveryRetention: SchedulerFixtures {
    private func open(
        _ directory: URL, _ sessions: FakeSessions, _ performer: any ItemPerformer = DataPath(),
        resumes: Bool = true, time: ManualClock = ManualClock()
    ) async throws -> TestQueue {
        try await openQueue(
            in: directory, sessions: sessions, itemPerformer: performer, resumesInterruptedTransfers: resumes,
            time: time)
    }

    private func isIdle(_ test: TestQueue) async -> Bool { await test.queue.wait { $0.isEmpty } }

    // MARK: Old items

    /// The limit is applied when a job ends, and when the queue starts.
    @Test(arguments: [false, true])
    func afterSevenDaysOnlyWhatRetryNeedsIsLeft(atStart: Bool) async throws {
        let fails = Watched(true)
        let performer = FakePerformer(script: { if $0.item.name == "f", fails.value { throw VFSError.readOnly } })
        let sessions = FakeSessions([
            try await memory([small("f"), TreeNode("a", .directory([small("x"), small("y")])), small("z")])
        ])
        try await withJournalDirectory { directory in
            let time = ManualClock()
            var test = try await open(directory, sessions, performer, time: time)
            let old = try await test.queue.submit(copy("f", "a"))
            #expect(try await test.end(of: old).state == .completedWithErrors)
            #expect(await isIdle(test))
            let all = try await test.queue.items(of: old).map(\.name).sorted()
            #expect(all == ["a", "f", "x", "y"])

            /// Another job ends, or another engine begins.
            func pass(_ duration: Duration) async throws {
                time.advance(by: duration)
                if atStart {
                    await test.queue.loseEngine()
                    test = try await open(directory, sessions, performer, time: time)
                } else {
                    let next = try await test.queue.submit(copy("z"))
                    #expect(try await test.end(of: next).state == .completed)
                    #expect(await isIdle(test))
                }
            }
            try await pass(week)
            #expect(try await test.queue.items(of: old).count == 4)
            try await pass(.seconds(1))
            #expect(try await test.queue.items(of: old).map(\.name) == ["f", "a"])

            fails.update { $0 = false }
            let before = performer.now.starts.count
            let end = try await test.retry(old)
            #expect(end.state == .completed && end.counters.itemsDone == 4)
            #expect(performer.now.starts.dropFirst(before).map(\.name) == ["f"])
            await test.queue.loseEngine()
        }
    }

    /// The clean-up of the cancelled job waits for its connection, and only its row says what is to be deleted.
    @Test func aJobInMemoryKeepsItsItemsUntilItHasLeft() async throws {
        let scene = try await Scene(far: far)
        scene.mode.update { $0 = .waits }
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let job = try await test.queue.submit(scene.job("one/X"))
            await scene.waiting.wait { $0 == 1 }
            await test.setConnected(false, far)
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            test.time.advance(by: week + .seconds(1))
            let next = try await test.queue.submit(spec(), items: [])
            #expect(try await test.state(of: next) == .completed)
            #expect(try await test.queue.items(of: job).map { $0.tempName != nil } == [true])

            try await test.queue.removeJobs([job])
            #expect(try await test.queue.items(of: job).count == 1)

            await test.setConnected(true, far)
            #expect(await isIdle(test))
            #expect(try await scene.server.tree("to").isEmpty)
            #expect(try await test.queue.items(of: job).isEmpty)
            await test.queue.loseEngine()
        }
    }

    // MARK: Removing jobs

    /// Leaves a job whose only item has failed with its partial data on the server.
    private func leaveFailed(_ source: String, of scene: Scene, in test: TestQueue) async throws -> JobID {
        let job = try await test.queue.submit(scene.job(source))
        #expect(try await test.end(of: job).state == .failed)
        #expect(await isIdle(test))
        return job
    }

    @Test func jobNumber1001GoesWithItsPartialData() async throws {
        let scene = try await Scene(far: far)
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let oldest = try await leaveFailed("one/X", of: scene, in: test)
            test.time.advance(by: .seconds(10))
            let second = try await leaveFailed("three/Y", of: scene, in: test)
            #expect(
                try await scene.server.tree("to") == [".X.cfmpart": .file(partial), ".Y.cfmpart": .file(partial)])
            test.time.advance(by: .seconds(10))
            try await test.queue.addFailedJobs(999)
            #expect(try await test.queue.jobIDs().contains(oldest))

            // It is the first to go, but there is no room for it without the oldest either.
            let completed = try await test.queue.submit(spec(), items: [])
            #expect(await test.queue.wait { (try? $0.jobIDs().contains(oldest)) == false })
            #expect(await isIdle(test))
            #expect(try await test.queue.jobIDs().count == 1000)
            #expect(try await !test.queue.jobIDs().contains(completed))
            #expect(try await test.queue.jobIDs().contains(second))
            #expect(try await scene.server.tree("to") == [".Y.cfmpart": .file(partial)])
            await #expect(throws: JournalError.unknownJob(oldest)) { try await test.queue.retryFailed(oldest) }
            await test.queue.loseEngine()
        }
    }

    @Test func completedJobsGoBeforeAnOlderFailedOne() async throws {
        let scene = try await Scene(far: far)
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let failed = try await leaveFailed("one/X", of: scene, in: test)
            var completed: [JobID] = []
            for _ in 0..<1200 {
                test.time.advance(by: .seconds(1))
                completed.append(try await test.queue.submit(spec(), items: []))
                #expect(await isIdle(test))
            }
            #expect(await test.queue.wait { (try? $0.jobIDs().count) == 1000 })
            #expect(try await test.queue.jobIDs() == Set([failed] + completed.suffix(999)))
            #expect(try await scene.server.tree("to") == [".X.cfmpart": .file(partial)])

            scene.mode.update { $0 = .passes }
            let retried = try await test.end(of: failed) { try await test.queue.retryFailed(failed) }
            #expect(retried.state == .completed)
            #expect(try await scene.server.tree("to") == ["X": .file(own)])
            #expect(scene.recorded.calls(.openWrite).last?.mode == .resume(at: UInt64(partial.count)))
            await test.queue.loseEngine()
        }
    }

    /// The oldest one is cancelled, and its clean-up waits.
    @Test func aJobInMemoryIsNotRemovedByTheLimit() async throws {
        let scene = try await Scene(far: far)
        scene.mode.update { $0 = .waits }
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let oldest = try await test.queue.submit(scene.job("one/X"))
            await scene.waiting.wait { $0 == 1 }
            await test.setConnected(false, far)
            try await test.queue.cancel(oldest)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            test.time.advance(by: .seconds(10))
            try await test.queue.addFailedJobs(1000)
            let completed = try await test.queue.submit(spec(), items: [])
            #expect(await test.queue.wait { (try? $0.jobIDs().contains(completed)) == false })
            for _ in 0..<1000 { await Task.yield() }
            #expect(try await test.queue.jobIDs().count == 1001)
            #expect(try await test.queue.jobIDs().contains(oldest))

            // It leaves the memory of the queue, and now it goes.
            await test.setConnected(true, far)
            #expect(await test.queue.wait { (try? $0.jobIDs().contains(oldest)) == false })
            #expect(try await scene.server.tree("to").isEmpty)
            await test.queue.loseEngine()
        }
    }

    /// The row of the failed item says that the file is its own, but another item is writing it.
    @Test func whatAnotherItemHasClaimedStays() async throws {
        let scene = try await Scene(far: far)
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let failed = try await leaveFailed("one/X", of: scene, in: test)
            let tempName = try #require(try await test.queue.items(of: failed)[0].tempName)
            scene.mode.update { $0 = .waits }
            let live = try await test.queue.submit(scene.job("two/X"))
            // It finds the partial file, which it cannot know, and asks.
            let conflict = try await test.conflicts(1)[0]
            try await test.answer(conflict, .startOver)
            await scene.waiting.wait { $0 == 1 }
            try await test.queue.change(failed) { $0.tempName = tempName }
            let removals = scene.recorded.calls(.remove).count

            try await test.queue.removeJobs([failed, live, JobID()])
            #expect(try await test.queue.jobIDs() == [live])
            #expect(scene.recorded.calls(.remove).count == removals)
            scene.mode.update { $0 = .passes }
            #expect(try await test.end(of: live).state == .completed)
            #expect(try await scene.server.tree("to") == ["X": .file(other)])
            #expect(await isIdle(test))
            await test.queue.loseEngine()
        }
    }

    enum Obstacle: CaseIterable, Sendable { case refused, offline }

    /// Deleting is best effort, and nobody waits for it.
    @Test(arguments: Obstacle.allCases)
    func aJobGoesAlsoIfItsPartialDataCannot(_ obstacle: Obstacle) async throws {
        var scene = try await Scene(far: far)
        let isRefused = Watched(false)
        scene.recorded.before = { call in
            if isRefused.value, call.operation == .remove { throw VFSError.permissionDenied(call.paths[0]) }
        }
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let jobs = [
                try await leaveFailed("one/X", of: scene, in: test),
                try await leaveFailed("three/Y", of: scene, in: test),
            ]
            if obstacle == .refused { isRefused.update { $0 = true } } else { await test.setConnected(false, far) }
            let calls = scene.recorded.calls.count
            try await test.queue.removeJobs(jobs)
            #expect(try await test.queue.jobIDs().isEmpty)
            #expect(await isIdle(test))
            #expect(await test.queue.partialData?.isEmpty == true)
            #expect((scene.recorded.calls.count == calls) == (obstacle == .offline))
            #expect(try await scene.server.tree("to").count == 2)
            await test.queue.loseEngine()
        }
    }

    /// Retry would go on from what is just being deleted.
    @Test func aJobThatIsBeingRemovedCannotBeRetried() async throws {
        let gate = Gate()
        let performer = FakePerformer(
            script: {
                try await savePart($0)
                throw VFSError.readOnly
            }, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let test = try await open(directory, FakeSessions(), performer)
            let job = try await test.queue.submit(spec(), items: [file("a")])
            #expect(try await test.end(of: job).state == .failed)
            let removal = Task { [queue = test.queue] in try await queue.removeJobs([job]) }
            await gate.reached()
            #expect(await test.queue.claims.isEmpty == false)
            await #expect(throws: JournalError.unknownJob(job)) { try await test.queue.retryFailed(job) }
            try await test.queue.raiseConflictsAgain()
            try await test.queue.cancel(job)
            // Others go on meanwhile.
            let next = try await test.queue.submit(spec(), items: [])
            #expect(try await test.state(of: next) == .completed)
            gate.open()
            try await removal.value
            #expect(try await test.queue.jobIDs() == [next])
            #expect(await isIdle(test))
            #expect(performer.now.starts.count == 1 && performer.now.discards.count == 1)
            await test.queue.loseEngine()
        }
    }

    // MARK: Removing jobs that are still being cleaned up

    /// A job whose two files have partial data, and are cancelled.
    private func cancelWithPartialData(in test: TestQueue) async throws -> JobID {
        let job = try await test.queue.submit(spec(), items: files(2, to: far))
        try await test.items(of: job) { $0.allSatisfy { $0.tempName != nil } }
        try await test.queue.cancel(job)
        return job
    }

    /// The clock of the queue stands still.
    @Test func theRemovalWaitsForTheCleanUpAfterACancel() async throws {
        let gate = Gate()
        let performer = FakePerformer(holds: true, script: savePart, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let test = try await open(directory, FakeSessions(), performer)
            let job = try await cancelWithPartialData(in: test)
            let isRemoved = Watched(false)
            let removal = Task { [queue = test.queue] in
                try await queue.removeJobsAfterCleanUp([job, JobID()])
                isRemoved.update { $0 = true }
            }
            await gate.reached()
            for _ in 0..<1000 { await Task.yield() }
            #expect(!isRemoved.value)
            #expect(try await test.queue.jobIDs() == [job])
            gate.open()
            try await removal.value
            #expect(try await test.queue.jobIDs().isEmpty)
            #expect(await isIdle(test))
            #expect(performer.now.discards.count == 2)
            await test.queue.loseEngine()
        }
    }

    /// Another job works all the time, and one of the given jobs can go.
    @Test func theRemovalDoesNotWaitForAConnection() async throws {
        let performer = FakePerformer(holds: true, script: savePart)
        try await withJournalDirectory { directory in
            let test = try await open(directory, FakeSessions(), performer)
            let live = try await test.queue.submit(spec(), items: [file("live")])
            let done = try await test.queue.submit(spec(), items: [])
            let waiting = try await test.queue.submit(spec(), items: files(2, to: far))
            try await test.items(of: waiting) { $0.allSatisfy { $0.tempName != nil } }
            await test.setConnected(false, far)
            try await test.queue.cancel(waiting)
            try await test.queue.removeJobsAfterCleanUp([waiting, done, live])
            #expect(await test.queue.isWorking)
            #expect(try await test.queue.jobIDs() == [live, waiting])
            #expect(performer.now.discards.isEmpty)
            await test.queue.loseEngine()
        }
    }

    /// The first call removes it, because its failed item has left something.
    @Test func aJobThatIsBeingRemovedAlreadyEndsTheWait() async throws {
        let gate = Gate()
        let performer = FakePerformer(
            script: {
                try await savePart($0)
                throw VFSError.readOnly
            }, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let test = try await open(directory, FakeSessions(), performer)
            let job = try await test.queue.submit(spec(), items: [file("a")])
            #expect(try await test.end(of: job).state == .failed)
            #expect(await isIdle(test))
            let first = Task { [queue = test.queue] in try await queue.removeJobs([job]) }
            await gate.reached()
            let second = Task { [queue = test.queue] in try await queue.removeJobsAfterCleanUp([job]) }
            for _ in 0..<1000 { await Task.yield() }
            gate.open()
            try await second.value
            try await first.value
            #expect(try await test.queue.jobIDs().isEmpty)
            await test.queue.loseEngine()
        }
    }

    enum End: CaseIterable, Sendable { case halt, inOrder }

    @Test(arguments: End.allCases)
    func theEndOfTheQueueEndsTheWait(_ end: End) async throws {
        let gate = Gate()
        let performer = FakePerformer(holds: true, script: savePart, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let test = try await open(directory, FakeSessions(), performer)
            let job = try await cancelWithPartialData(in: test)
            await gate.reached()
            let removal = Task { [queue = test.queue] in try await queue.removeJobsAfterCleanUp([job]) }
            for _ in 0..<1000 { await Task.yield() }
            switch end {
            case .halt:
                await test.queue.halt(diskFull)
                gate.open()
                await #expect(throws: diskFull) { try await removal.value }
            case .inOrder:
                let ending = Task { [queue = test.queue] in await queue.endInOrder() }
                #expect(await test.queue.wait { $0.isEnding })
                // Only the clean-up of the first file goes on to its end.
                gate.open()
                #expect(await ending.value)
                await #expect(throws: QueueHasShutDown()) { try await removal.value }
                #expect(performer.now.discards.count == 1)
            }
            await test.queue.waitUntilStopped()
        }
    }

    // MARK: Marker folders of items

    enum Place: String, CaseIterable, Sendable {
        case parentOfTarget = "to"
        case parentOfSource = "from"
        case replacedFolder = "to/entry"
    }

    /// The engine was lost while the item had its marker there, and the user cancels the job instead of resuming it.
    @Test(arguments: Place.allCases)
    func aCancelRemovesTheMarkerOfAnInterruptedItem(_ place: Place) async throws {
        let memory = InMemoryFileSystem()
        let isFolder = place == .replacedFolder
        try await memory.make(["from": .directory, "to": .directory])
        if isFolder {
            try await memory.make(["from/entry": .directory, "to/entry": .directory])
        } else {
            try await memory.make(["from/entry": .file(own)])
        }
        let sources = [SourceRef(location: try .at("from/entry"))]
        let operation: JobSpec.Operation =
            isFolder
            ? .copy(sources: sources, destinationDirectory: try .at("to"))
            : .move(sources: sources, destinationDirectory: try .at("to"))
        try await withJournalDirectory { directory in
            let sessions = FakeSessions([memory])
            let first = try await open(directory, sessions, FakePerformer(holds: true))
            let job = try await first.queue.submit(JobSpec(operation: operation))
            let item = try await first.item(of: job, in: .running)
            await first.queue.loseEngine()
            let name = FolderMarker.name(for: job, item: item.item.id).display
            let foreignName = FolderMarker.name(for: job, item: item.item.id + 1).display
            try await memory.make([
                "\(place.rawValue)/\(name)": .directory, "\(place.rawValue)/\(foreignName)": .directory,
            ])
            var expected = try await memory.tree()
            expected["\(place.rawValue)/\(name)"] = nil

            let second = try await open(directory, sessions, resumes: false)
            try await second.queue.cancel(job)
            #expect(await isIdle(second))
            #expect(try await memory.tree() == expected)
            #expect(try await second.queue.items(of: job).map(\.wasInterrupted) == [false])
            await second.queue.loseEngine()
        }
    }

    // MARK: Marker folders of the lister

    enum Left: CaseIterable, Sendable { case marker, folderWithContent, file, similarName }

    @Test(arguments: Left.allCases)
    func aCancelRemovesOnlyTheMarkerOfTheRestoredLister(_ left: Left) async throws {
        let scene = try await Scene(far: far)
        try await withJournalDirectory { directory in
            let sessions = scene.sessions
            sessions.setStatus(of: far, isConnected: false)
            let first = try await open(directory, sessions)
            let job = try await first.queue.submit(scene.job("box"))
            try await first.queue.pause(job)
            await first.queue.loseEngine()
            #expect(try await scene.server.tree("to").isEmpty)
            let marker = "to/\(FolderMarker.name(for: left == .similarName ? JobID() : job).display)"
            try await scene.server.make([marker: left == .file ? .file(foreign) : .directory])
            if left == .folderWithContent { try await scene.server.put(foreign, at: "\(marker)/file") }
            let before = try await scene.server.tree()

            sessions.setStatus(of: far)
            let second = try await open(directory, sessions, resumes: false)
            #expect(scene.markerCalls(of: job) == 0)
            try await second.queue.cancel(job)
            #expect(await isIdle(second))
            #expect(try await scene.server.tree() == (left == .marker ? ["to": .directory] : before))
            await second.queue.loseEngine()
        }
    }

    /// A lister that nobody has stopped at the wrong moment has left nothing.
    @Test func anOrdinaryJobMakesNoExtraCall() async throws {
        let scene = try await Scene(far: far)
        try await withJournalDirectory { directory in
            var test = try await open(directory, scene.sessions)
            // One that ends, one that is cancelled, and two that fail and are retried, one of them after a restart.
            let done = try await test.queue.submit(scene.job("small"))
            #expect(try await test.end(of: done).state == .completed)
            scene.mode.update { $0 = .waits }
            let cancelled = try await test.queue.submit(scene.job("two/X"))
            await scene.waiting.wait { $0 == 1 }
            try await test.queue.cancel(cancelled)
            #expect(await isIdle(test))
            scene.mode.update { $0 = .fails }
            let failed = [
                try await leaveFailed("one/X", of: scene, in: test),
                try await leaveFailed("three/Y", of: scene, in: test),
            ]
            scene.mode.update { $0 = .passes }
            #expect(try await test.retry(failed[0]).state == .completed)
            await test.queue.loseEngine()
            test = try await open(directory, scene.sessions)
            #expect(try await test.retry(failed[1]).state == .completed)
            #expect(await isIdle(test))
            #expect(scene.markerCalls(of: done, cancelled, failed[0], failed[1]) == 0)
            await test.queue.loseEngine()
        }
    }

    /// The lister has used all its attempts because its marker could not be removed. Retry comes while the queue removes
    /// that, and the next lister makes one with the same name.
    @Test func theNextListerWaitsUntilTheMarkerIsGone() async throws {
        let isSweeping = Watched(false)
        let gate = Gate()
        var scene = try await Scene(far: far)
        // The end of the path of the destination, so it could be this folder.
        try await scene.near.make(["box/to": .directory])
        scene.recorded.before = { call in
            guard call.paths.contains(where: { isMarker($0) }) else { return }
            // The lister looks for it on the other side.
            if call.operation == .stat, !isSweeping.value {
                isSweeping.update { $0 = true }
                await gate.pass()
            }
            if call.operation == .remove, !isSweeping.value { throw VFSError.serverBusy() }
        }
        try await withJournalDirectory { directory in
            let test = try await open(directory, scene.sessions)
            let job = try await test.queue.submit(scene.job("box"))
            while !isSweeping.value, !Task.isCancelled {
                test.time.advance(by: .seconds(1))
                await Task.yield()
            }
            #expect(try await test.state(of: job) == .failed)
            #expect(try await scene.server.tree("to").count == 1)

            let calls = scene.markerCalls(of: job)
            try await test.queue.retryFailed(job)
            for _ in 0..<1000 { await Task.yield() }
            #expect(await !test.queue.isListing(job))
            #expect(scene.markerCalls(of: job) == calls)
            gate.open()
            await test.changes.wait { $0.last?.state == .completed }
            #expect(await isIdle(test))
            let expected: [String: Node] = [
                "box": .directory, "box/to": .directory, "box/x": .file(foreign),
            ]
            #expect(try await scene.server.tree("to") == expected)
            await test.queue.loseEngine()
        }
    }
}
