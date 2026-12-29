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
/// The bytes of a copy that broke off.
private let partial = Data(own.prefix(2 * chunk))
private let otherPartial = Data(other.prefix(2 * chunk))
private let failure = VFSError.other(domain: "RecoveryQueueTests", code: 1, message: "")

extension TransferQueue {
    /// The engine is gone: a halted queue writes nothing more to the journal, and its tasks end without a clean-up.
    fileprivate func crash() {
        let error = DatabaseError(code: 13)
        halt(error)
    }

    fileprivate func removeOldItems() throws { try journal.removeOldItems() }
}

/// A folder tree here, and a server whose third chunk waits or fails as long as `mode` says so.
private struct Scene {
    enum Mode: Sendable { case passes, waits, fails }

    let near = InMemoryFileSystem()
    let server: InMemoryFileSystem
    let mode = Watched(Mode.waits)
    /// A copy that goes on has no third chunk, so it waits at its first.
    let waitsAtOnce = Watched(false)
    /// A sink is at its third chunk.
    let isWaiting = Watched(0)
    var recordedNear: RecordingFileSystem
    var recorded: RecordingFileSystem
    let sessions: FakeSessions
    private let forgotten = Watched(0)

    init(far: FileSystemID) async throws {
        server = InMemoryFileSystem(id: far)
        try await near.make([
            "one": .directory, "one/X": .file(own), "two": .directory, "two/X": .file(other),
            "box": .directory, "box/X": .file(other), "side": .directory, "side/box": .directory,
            "side/box/Y": .file(other),
        ])
        try await server.make(["to": .directory, "to/box": .directory])
        recordedNear = RecordingFileSystem(near)
        recorded = RecordingFileSystem(
            HookedFileSystem(
                wrapped: server,
                beforeWrite: { [mode, isWaiting, waitsAtOnce] written in
                    guard written >= 2 * chunk || waitsAtOnce.value, mode.value != .passes else { return }
                    if mode.value == .fails { throw failure }
                    isWaiting.update { $0 += 1 }
                    await mode.wait { $0 != .waits }
                    try Task.checkCancellation()
                }))
        sessions = FakeSessions([recordedNear, recorded])
    }

    func job(
        _ source: String, to folder: String = "to", moves: Bool = false, policy: ConflictPolicy = .ask
    ) throws -> JobSpec {
        let sources = [SourceRef(location: try .at(source))]
        let to = try Location.at(folder, on: server.id)
        return JobSpec(
            operation: moves
                ? .move(sources: sources, destinationDirectory: to) : .copy(sources: sources, destinationDirectory: to),
            conflictPolicy: policy)
    }

    /// To the server, since `forgetCalls`.
    func calls(_ operation: RecordingFileSystem.Operation) -> [RecordingFileSystem.Call] {
        recorded.calls.dropFirst(forgotten.value).filter { $0.operation == operation }
    }

    func forgetCalls() { forgotten.update { $0 = recorded.calls.count } }

    /// Returns when `count` copies have two chunks at the server.
    func waits(_ count: Int = 1) async { await isWaiting.wait { $0 >= count } }
}

/// transfers.md section 14.3: what a new queue makes of the journal of an earlier one.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RecoveryQueue: SchedulerFixtures {
    /// `first` leaves the journal as it is when the engine is lost, or with `inOrder` has shut down. `between` can change
    /// it, and `second` has a queue
    /// that has restored what is there.
    private func afterACrash<Left: Sendable>(
        runningItems: (Int, Int) = (4, 4), inOrder: Bool = false, resumes: Bool = true, restores: Bool = true,
        sessions: FakeSessions = FakeSessions(),
        performers: (FakePerformer, FakePerformer) = (FakePerformer(holds: true), FakePerformer()),
        itemPerformer: (any ItemPerformer)? = nil, first: (TestQueue) async throws -> Left,
        between: (Journal, Left) async throws -> Void = { _, _ in }, second: (TestQueue, Left) async throws -> Void
    ) async throws {
        try await withJournalDirectory { directory in
            var left: Left?
            try await withQueue(
                runningItems: runningItems.0, sessions: sessions, performer: performers.0, itemPerformer: itemPerformer,
                directory: directory
            ) { test in
                left = try await first(test)
                await test.queue.crash()
                #expect(
                    await test.queue.wait {
                        $0.runs.isEmpty && $0.active.values.allSatisfy { $0.lister == nil && $0.cleanUp == nil }
                    })
                if inOrder { try await test.queue.shutDown() }
            }
            let known = try #require(left)
            do {
                let journal = try Journal(
                    directory: directory, engineBuild: "1", systemBootedAt: .distantPast,
                    resumesInterruptedTransfers: resumes)
                try await between(journal, known)
                if inOrder { try journal.markCleanShutdown() }
            }
            try await withQueue(
                runningItems: runningItems.1, sessions: sessions, performer: performers.1, itemPerformer: itemPerformer,
                directory: directory, restores: restores, resumesInterruptedTransfers: resumes
            ) { test in try await second(test, known) }
        }
    }

    private func names(_ test: TestQueue) -> [String] { test.performer.now.starts.map(\.name) }

    // MARK: Jobs

    @Test(arguments: [true, false])
    func unfinishedJobsGoOnOrStayPaused(resumes: Bool) async throws {
        let sessions = FakeSessions()
        let before = FakePerformer(
            holds: true,
            script: { [far] work in
                guard work.item.name == "lost" else { return }
                sessions.setStatus(of: far, isConnected: false)
                throw VFSError.connectionRefused
            })
        try await withJournalDirectory { directory in
            var jobs: [JobID] = []
            try await withQueue(runningItems: 1, sessions: sessions, performer: before, directory: directory) { test in
                jobs.append(try await test.queue.submit(spec(), items: [file("lost", to: far)]))
                try await test.item(of: jobs[0], in: .waitingForConnection)
                jobs.append(try await test.queue.submit(spec(), items: files(2, "running")))
                jobs.append(try await test.queue.submit(spec(), items: [file("paused")]))
                try await test.queue.pause(jobs[2])
                jobs.append(try await test.queue.submit(spec(), items: [file("queued")]))
                await before.started(2)
                #expect(
                    try await test.queue.jobs().map(\.state) == [.waitingForConnection, .running, .paused, .queued])
                await test.queue.crash()
                #expect(await test.queue.wait { $0.runs.isEmpty })
            }
            sessions.setStatus(of: far, isConnected: true)
            try await withQueue(
                sessions: sessions, directory: directory, restores: true, resumesInterruptedTransfers: resumes
            ) { test in
                if resumes {
                    for job in [jobs[0], jobs[1], jobs[3]] {
                        #expect(try await test.end(of: job).state == .completed)
                    }
                    #expect(names(test).sorted() == ["lost", "queued", "running0", "running1"])
                    #expect(try await test.state(of: jobs[2]) == .paused)
                } else {
                    let restored = try await test.queue.jobs()
                    #expect(restored.prefix(3).map(\.state) == [.paused, .paused, .paused])
                    #expect(restored.filter { $0.pauseReason == .restoredPaused }.map(\.id) == [jobs[0], jobs[1]])
                    // It had not begun, so there is nothing to resume.
                    #expect(try await test.end(of: jobs[3]).state == .completed)
                    #expect(names(test) == ["queued"])
                }
                for job in resumes ? [jobs[2]] : Array(jobs.prefix(3)) {
                    try await test.queue.resume(job)
                    let end = try await test.end(of: job)
                    #expect(end.state == .completed && end.counters.itemsDone == end.counters.itemsTotal)
                }
                #expect(names(test).count == 5)
                #expect(await test.queue.wait { $0.isEmpty })
            }
        }
    }

    @Test func aRestoredPausedJobCanBeCancelledMovedAndResumed() async throws {
        let held = FakePerformer(holds: true)
        try await afterACrash(runningItems: (4, 1), resumes: false, performers: (FakePerformer(holds: true), held)) {
            test in
            var jobs: [JobID] = []
            for name in ["a", "b", "c", "d"] { jobs.append(try await test.queue.submit(spec(), items: [file(name)])) }
            await test.performer.started(4)
            return jobs
        } second: { test, jobs in
            #expect(try await test.queue.jobs().allSatisfy { $0.pauseReason == .restoredPaused })
            try await test.queue.cancel(jobs[0])
            #expect(try await test.queue.items(of: jobs[0]).map(\.item.state) == [.cancelled])
            for job in jobs.dropFirst() { try await test.queue.resume(job) }
            try await test.queue.reorder(jobs[3], before: jobs[2])
            await held.started(1)
            held.releaseAll()
            for job in jobs.dropFirst() { #expect(try await test.end(of: job).state == .completed) }
            #expect(names(test) == ["b", "d", "c"])
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    /// Its items wait for the user, not for a slot.
    @Test(arguments: [false, true])
    func openQuestionsAreAskedAgainOnce(isPaused: Bool) async throws {
        let performers = (
            FakePerformer(script: { try findNameTaken(.fileExists, $0) }),
            FakePerformer(script: { try findNameTaken(.fileExists, $0) })
        )
        try await afterACrash(performers: performers) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            _ = try await test.conflicts(1)
            if isPaused { try await test.queue.pause(job) }
            return job
        } second: { test, job in
            #expect(try await test.state(of: job) == (isPaused ? .paused : .running))
            #expect(names(test).isEmpty)
            try await test.queue.raiseConflictsAgain()
            if isPaused {
                #expect(names(test).isEmpty)
                try await test.queue.resume(job)
            }
            let conflict = try await test.conflicts(1)[0]
            #expect(conflict.jobID == job && conflict.kind == .fileExists)
            let end = try await test.end(of: job) { try await test.answer(conflict, .replace) }
            #expect(end.state == .completed)
            #expect(test.conflicts.value.count == 1)
        }
    }

    @Test func aRemoteJobWaitsForItsSessionWithoutAnAttempt() async throws {
        let sessions = FakeSessions()
        let before = FakePerformer(script: { _ in throw VFSError.connectionLost })
        try await afterACrash(sessions: sessions, performers: (before, FakePerformer())) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            let item = try await test.item(of: job, in: .retryWait)
            #expect(item.attempts == 1 && item.wasInterrupted)
            sessions.setStatus(of: far, isConnected: false)
            return job
        } second: { test, job in
            #expect(try await test.state(of: job) == .waitingForConnection)
            #expect(names(test).isEmpty)
            #expect(try await test.queue.items(of: job)[0].attempts == 1)
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
            let item = try await test.queue.items(of: job)[0]
            #expect(item.attempts == 1 && !item.wasInterrupted)
        }
    }

    // MARK: Listing

    /// The engine is lost before the batch with this number of `b`.
    @Test(arguments: 0...2)
    func listingGoesOnWithoutMakingAnItemTwice(batch: Int) async throws {
        let isLost = Watched(false)
        let isBlocking = Watched(true)
        let tree = [TreeNode("a", .directory([TreeNode("b", .directory([small("x"), small("y")])), small("z")]))]
        let source = HookedFileSystem(
            wrapped: try await memory(tree, listBatchSize: 1),
            beforeBatch: { directory, number in
                guard isBlocking.value, directory.components.last?.display == "b", number == batch else { return }
                isLost.update { $0 = true }
                await isBlocking.wait { !$0 }
            })
        try await afterACrash(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            await isLost.wait { $0 }
            return job
        } between: { _, _ in
            isBlocking.update { $0 = false }
        } second: { test, job in
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(try await test.queue.items(of: job).map(\.name).sorted() == ["a", "b", "x", "y", "z"])
            #expect(try await test.queue.directoriesToList(of: job).isEmpty)
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    /// The engine was lost while the lister had its folder in the destination.
    @Test func aRestoredListerRemovesItsOldMarker() async throws {
        let (isLost, isBlocking) = (Watched(false), Watched(true))
        let source = HookedFileSystem(
            wrapped: try await memory([small("f")]),
            beforeStat: { _ in
                isLost.update { $0 = true }
                await isBlocking.wait { !$0 }
            })
        let server = InMemoryFileSystem(id: far)
        try await server.make(["in": .directory])
        try await afterACrash(sessions: FakeSessions([source, server])) { test in
            let job = try await test.queue.submit(copy("f"))
            await isLost.wait { $0 }
            return job
        } between: { _, job in
            try await server.createDirectory(path("in").appending(FolderMarker.name(for: job)))
            isBlocking.update { $0 = false }
        } second: { test, job in
            let end = try await test.end(of: job)
            #expect(end.state == .completed && end.counters.itemsDone == 1)
        }
        #expect(try await server.tree("in").isEmpty)
    }

    /// With a folder that was still to list, that one has the error, and it counts once.
    @Test(arguments: [false, true])
    func aJobWhoseListerHadFailedDoesNotEndAsCompleted(withFolder: Bool) async throws {
        let error = withFolder ? VFSError.timedOut : .protocolViolation(detail: "")
        let near = HookedFileSystem(
            wrapped: try await memory([small("f"), TreeNode("a", .directory([small("x")]))]),
            beforeBatch: { directory, _ in if directory.components.last?.display == "a" { throw error } })
        let sessions = FakeSessions([near], beforeBrowse: { [far] in if $0 == far { throw error } })
        try await afterACrash(sessions: sessions) { test in
            let sources = [try Location.at("f"), withFolder ? try .at("a") : try .at("b", on: far)]
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: sources.map { SourceRef(location: $0) }, destinationDirectory: .at("in"))))
            // The lister uses all its attempts.
            for _ in 1..<(withFolder ? RetryPolicy.maxAttempts : 1) {
                await test.time.waitForSleeper()
                test.time.advance(by: .seconds(3600))
            }
            #expect(await test.queue.wait { $0.active[job]?.job.expansionFailure != nil })
            #expect(await test.queue.wait { $0.active[job]?.job.expansionFailure?.isOnItem == withFolder })
            #expect(try await test.queue.items(of: job)[0].item.state == .running)
            return job
        } second: { test, job in
            let end = try await test.end(of: job)
            #expect(end.state == .completedWithErrors)
            #expect(end.summary?.frequentErrors == [JobSummary.ErrorCount(error: error, count: 1)])
        }
    }

    @Test func retryListsNothingAgainAfterOldItemsAreGone() async throws {
        let listed = Watched(0)
        let source = HookedFileSystem(
            wrapped: try await memory([small("f"), TreeNode("a", .directory([small("x"), small("y")]))]),
            beforeStat: { _ in listed.update { $0 += 1 } }, beforeBatch: { _, _ in listed.update { $0 += 1 } })
        let before = FakePerformer(script: { if $0.item.name == "f" { throw VFSError.readOnly } })
        try await afterACrash(sessions: FakeSessions([source]), performers: (before, FakePerformer())) { test in
            let job = try await test.queue.submit(copy("f", "a"))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(await test.queue.wait { $0.isEmpty })
            return job
        } second: { test, job in
            // The clock of the first queue was at the reference date.
            try await test.queue.removeOldItems()
            #expect(try await test.queue.items(of: job).map(\.name) == ["f", "a"])
            listed.update { $0 = 0 }
            #expect(try await test.retry(job).state == .completed)
            #expect(names(test) == ["f"] && listed.value == 0)
            #expect(try await test.queue.items(of: job).map(\.name) == ["f", "a"])
        }
    }

    // MARK: Partial data

    private func setBytesDone(_ count: UInt64, of job: JobID, in journal: Journal) throws {
        var record = try #require(try journal.job(job))
        var item = try journal.items(of: job)[0]
        try record.update(&item) { $0.bytesDone = count }
        try journal.save(record, items: [item])
    }

    @Test func theLengthOfTheFileIsWhereItGoesOn() async throws {
        let scene = try await Scene(far: far)
        try await afterACrash(inOrder: true, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let job = try await test.queue.submit(scene.job("one/X"))
            await scene.waits()
            return job
        } between: { journal, job in
            #expect(try await scene.server.content("to/.X.cfmpart") == partial)
            #expect(try journal.items(of: job).map(\.wasInterrupted) == [true])
            try setBytesDone(5, of: job, in: journal)
            scene.mode.update { $0 = .passes }
            scene.forgetCalls()
        } second: { test, job in
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(scene.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(partial.count))])
            #expect(try await scene.server.content("to/X") == own)
        }
    }

    /// What a run reports from its first moment on.
    @Test func progressStartsAtTheLengthOfTheFile() async throws {
        let scene = try await Scene(far: far)
        try await afterACrash(inOrder: true, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let job = try await test.queue.submit(scene.job("one/X"))
            await scene.waits()
            return job
        } between: { journal, job in
            try setBytesDone(5, of: job, in: journal)
            scene.isWaiting.update { $0 = 0 }
            scene.waitsAtOnce.update { $0 = true }
        } second: { test, job in
            await scene.waits()
            #expect(await test.queue.wait { $0.runs.first?.control.bytesDone == UInt64(partial.count) })
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(try await test.item(of: job, in: .paused).item.bytesDone == UInt64(partial.count))
        }
    }

    /// `y` was skipped before the restart, and the lister and the outcomes are only in the journal.
    @Test func aMovedFolderKeepsWhatWasSkippedInIt() async throws {
        let scene = try await Scene(far: far)
        try await scene.near.make(["m": .directory, "m/x": .file(own), "m/y": .file(other)])
        try await scene.server.make(["to/m": .directory, "to/m/y": .file(own)])
        try await afterACrash(sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let job = try await test.queue.submit(scene.job("m", moves: true))
            let folder = try await test.conflicts(1)[0]
            try await test.answer(folder, .merge)
            let file = try await test.conflicts(2)[1]
            try await test.answer(file, .skip)
            await scene.waits()
            #expect(try await test.queue.names(.skipped, of: job) == ["y"])
            return job
        } between: { _, _ in
            scene.mode.update { $0 = .passes }
        } second: { test, job in
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
        }
        #expect(try await scene.near.tree("m") == ["y": .file(other)])
        #expect(try await scene.server.tree("to/m") == ["x": .file(own), "y": .file(own)])
    }

    // MARK: Interrupted runs

    @Test func aPauseInTheMiddleOfARenameIsMarked() async throws {
        let performer = FakePerformer(holds: true)
        try await afterACrash(performers: (performer, FakePerformer())) { test in
            var rename = try file("a")
            rename.action = .moveByRename
            let job = try await test.queue.submit(spec(), items: [rename])
            await performer.started(1)
            #expect(try await !test.queue.items(of: job)[0].wasInterrupted)
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(try await test.item(of: job, in: .paused).wasInterrupted)
            return job
        } second: { test, job in
            #expect(try await test.queue.items(of: job)[0].wasInterrupted)
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.performer.now.starts.map(\.item.wasInterrupted) == [true])
            #expect(try await !test.queue.items(of: job)[0].wasInterrupted)
        }
    }

    /// Only what says nothing about the item marks it.
    @Test(arguments: [
        (VFSError.connectionLost as any Error, JobItem.State.retryWait, true),
        (VFSError.readOnly, .failed, false),
        (ConflictOutcome.skip(warning: nil), .skipped, false),
        (ConflictOutcome.ask(.fileExists, source: incoming, destination: existing), .needsDecision, false),
    ])
    func aRunIsMarkedByHowItEnds(error: any Error, state: JobItem.State, isMarked: Bool) async throws {
        let performer = FakePerformer(script: { _ in throw error })
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.item(of: job, in: state).wasInterrupted == isMarked)
        }
    }

    // MARK: Owed clean-ups

    /// Leaves a cancelled item whose clean-up had no connection.
    private func cancelWithoutConnection(_ scene: Scene, in test: TestQueue) async throws -> JobID {
        let job = try await test.queue.submit(scene.job("one/X"))
        await scene.waits()
        await test.setConnected(false, far)
        try await test.queue.cancel(job)
        #expect(await test.queue.wait { $0.runs.isEmpty })
        #expect(try await test.queue.items(of: job)[0].tempName?.display == ".X.cfmpart")
        #expect(try await scene.server.content("to/.X.cfmpart") == partial)
        return job
    }

    private func owesNothing(_ job: JobID, in test: TestQueue) async throws -> Bool {
        try await test.queue.items(of: job).allSatisfy {
            $0.item.state == .cancelled && $0.tempName == nil && !$0.isDirectPartial && !$0.wasInterrupted
        }
    }

    @Test(arguments: [false, true])
    func anOwedCleanUpRunsOnceItsConnectionIsThere(isConnected: Bool) async throws {
        let scene = try await Scene(far: far)
        try await afterACrash(sessions: scene.sessions, itemPerformer: DataPath()) { test in
            try await cancelWithoutConnection(scene, in: test)
        } between: { _, _ in
            scene.sessions.setStatus(of: far, isConnected: isConnected)
        } second: { test, job in
            if !isConnected {
                #expect(await test.queue.claims.isEmpty)
                #expect(try await scene.server.content("to/.X.cfmpart") == partial)
                #expect(try await !owesNothing(job, in: test))
                await test.setConnected(true, far)
            }
            #expect(await test.queue.wait { $0.isEmpty })
            let left = try await scene.server.tree("to")
            #expect(left == ["box": .directory])
            #expect(try await owesNothing(job, in: test))
        }
    }

    @Test func anOwedCleanUpHasItsClaimBeforeItDeletes() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let claims = Watched<[Int]>([])
        let after = FakePerformer(discard: { _ in
            await queue.wait { $0 != nil }
            let count = await queue.value?.claims.count ?? 0
            claims.update { $0.append(count) }
        })
        try await afterACrash(performers: (FakePerformer(holds: true, script: savePart), after)) { test in
            let job = try await test.queue.submit(spec(), items: [file("a", to: far)])
            try await test.items(of: job) { $0[0].tempName != nil }
            await test.setConnected(false, far)
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            test.sessions.setStatus(of: far, isConnected: true)
            return job
        } between: { _, _ in
        } second: { test, job in
            queue.update { $0 = test.queue }
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(claims.value.count == 1 && claims.value[0] > 0)
            let isSettled = try await owesNothing(job, in: test)
            #expect(isSettled)
        }
    }

    /// The rename of a folder leaves no partial data, but perhaps the folder with which it tried whether it can rename at all.
    @Test func anInterruptedRenameThatWasCancelledIsCleanedUpAfterARestart() async throws {
        let performers = (FakePerformer(holds: true), FakePerformer())
        try await afterACrash(performers: performers) { test in
            var rename = try file("a")
            rename.action = .moveByRename
            rename.kind = .directory
            let job = try await test.queue.submit(spec(), items: [rename])
            await test.performer.started(1)
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(try await test.queue.items(of: job).map(\.wasInterrupted) == [true])
            return job
        } second: { test, job in
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(performers.1.now.discards.flatMap(\.items).map(\.item.jobID) == [job])
            let isSettled = try await owesNothing(job, in: test)
            #expect(isSettled)
        }
    }

    /// It must not keep others from the place while it waits.
    @Test func anOwedCleanUpThatLosesItsConnectionGivesItsClaimBack() async throws {
        let sessions = FakeSessions()
        let isLost = Watched(false)
        let after = FakePerformer(discard: { [far] _ in
            guard !isLost.value else { return }
            sessions.setStatus(of: far, isConnected: false)
            isLost.update { $0 = true }
            throw VFSError.connectionLost
        })
        let performers = (FakePerformer(holds: true, script: savePart), after)
        try await afterACrash(sessions: sessions, performers: performers) { test in
            let job = try await test.queue.submit(spec(), items: [file("a", to: far)])
            try await test.items(of: job) { $0[0].tempName != nil }
            await test.setConnected(false, far)
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            sessions.setStatus(of: far, isConnected: true)
            return job
        } second: { test, job in
            await isLost.wait { $0 }
            #expect(await test.queue.wait { $0.claims.isEmpty })
            #expect(try await !owesNothing(job, in: test))
            await test.setConnected(true, far)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(after.now.discards.count == 2)
            let isSettled = try await owesNothing(job, in: test)
            #expect(isSettled)
        }
    }

    /// The row says that the file is its own, but a later item has written it since.
    private func owe(_ job: JobID, in journal: Journal) throws {
        var item = try journal.items(of: job)[0]
        item.tempName = FileName(raw: Data(".X.cfmpart".utf8))
        try journal.save(#require(try journal.job(job)), items: [item])
    }

    /// One job that was cancelled and cleaned up, and one that has its partial data at the same place.
    private func leaveTwo(_ scene: Scene, isLive: Bool, in test: TestQueue) async throws -> [JobID] {
        let first = try await test.queue.submit(scene.job("one/X"))
        await scene.waits()
        try await test.queue.cancel(first)
        #expect(await test.queue.wait { $0.isEmpty })
        #expect(try await scene.server.tree("to") == ["box": .directory])
        if !isLive { scene.mode.update { $0 = .fails } }
        let second = try await test.queue.submit(scene.job("two/X"))
        if isLive { await scene.waits(2) } else { #expect(try await test.end(of: second).state == .failed) }
        return [first, second]
    }

    @Test(arguments: [false, true])
    func theFileOfALaterItemIsNotDeleted(isLive: Bool) async throws {
        let scene = try await Scene(far: far)
        try await afterACrash(inOrder: true, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            try await leaveTwo(scene, isLive: isLive, in: test)
        } between: { journal, jobs in
            try owe(jobs[0], in: journal)
            scene.mode.update { $0 = .waits }
            scene.isWaiting.update { $0 = 0 }
            scene.waitsAtOnce.update { $0 = true }
            scene.forgetCalls()
        } second: { test, jobs in
            if isLive { await scene.waits() }
            let first = jobs[0]
            #expect(await test.queue.wait { $0.active[first] == nil })
            #expect(try await owesNothing(jobs[0], in: test))
            #expect(scene.calls(.remove).isEmpty)
            if !isLive {
                #expect(try await scene.server.content("to/.X.cfmpart") == otherPartial)
                #expect(try await test.queue.items(of: jobs[1])[0].tempName != nil)
                try await test.queue.retryFailed(jobs[1])
            }
            scene.mode.update { $0 = .passes }
            #expect(try await test.end(of: jobs[1]).state == .completed)
            #expect(scene.calls(.openWrite).first?.mode == .resume(at: UInt64(partial.count)))
            #expect(try await scene.server.content("to/X") == other)
        }
    }

    @Test func aWaitingCleanUpIsForgottenWhenAnotherItemTakesThePlace() async throws {
        let scene = try await Scene(far: far)
        try await afterACrash(inOrder: true, sessions: scene.sessions, itemPerformer: DataPath()) { test in
            try await leaveTwo(scene, isLive: false, in: test)
        } between: { journal, jobs in
            try owe(jobs[0], in: journal)
            scene.sessions.setStatus(of: far, isConnected: false)
            scene.mode.update { $0 = .passes }
            scene.forgetCalls()
        } second: { test, jobs in
            #expect(try await !owesNothing(jobs[0], in: test))
            // Gets its claim although it cannot start.
            try await test.queue.retryFailed(jobs[1])
            #expect(try await owesNothing(jobs[0], in: test))
            let first = jobs[0]
            #expect(await test.queue.wait { $0.active[first] == nil })
            await test.setConnected(true, far)
            #expect(try await test.end(of: jobs[1]).state == .completed)
            #expect(scene.calls(.remove).isEmpty)
            #expect(scene.calls(.openWrite).first?.mode == .resume(at: UInt64(partial.count)))
            #expect(try await scene.server.content("to/X") == other)
        }
    }

    @Test func withoutTheJournalNothingIsRestoredOrDeleted() async throws {
        let asks = FakePerformer(
            holds: true,
            script: { work in
                if work.item.name == "asks" { try findNameTaken(.fileExists, work) }
                try await savePart(work)
            })
        let after = FakePerformer()
        try await afterACrash(restores: false, performers: (asks, after)) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", to: far)])
            try await test.items(of: first) { $0[0].tempName != nil }
            await test.setConnected(false, far)
            try await test.queue.cancel(first)
            // This one is moved to `running` by the restore.
            let second = try await test.queue.submit(spec(), items: [file("asks"), file("b")])
            _ = try await test.conflicts(1)
            test.sessions.setStatus(of: far, isConnected: true)
            return [first, second]
        } second: { test, jobs in
            await test.queue.beforeEachWrite { [diskFull] in throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.restore() }
            await #expect(throws: diskFull) { try await test.queue.resume(jobs[1]) }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(after.now.discards.isEmpty && after.now.starts.isEmpty)
            let owed = try await test.queue.items(of: jobs[0])[0]
            #expect(owed.tempName == .part)
        }
    }

    // MARK: Folders that are replaced

    /// The copy of the move is in place, and only its source is still to be removed.
    @Test(arguments: [false, true])
    func aMoveForgetsItsCopyOnlyIfTheFolderIsReplaced(replaces: Bool) async throws {
        var scene = try await Scene(far: far)
        scene.mode.update { $0 = .passes }
        let isDenied = Watched(true)
        scene.recordedNear.before = { call in
            if call.operation == .remove, isDenied.value { throw VFSError.connectionLost }
        }
        let sessions = FakeSessions([scene.recordedNear, scene.recorded])
        try await afterACrash(sessions: sessions, itemPerformer: DataPath()) { [scene] test in
            let job = try await test.queue.submit(scene.job("one/X", to: "to/box", moves: true))
            #expect(try await test.item(of: job, in: .retryWait).step == .copied)
            try await test.queue.pause(job)
            return job
        } between: { _, _ in
            isDenied.update { $0 = false }
        } second: { [scene] test, job in
            let second = try await test.queue.submit(scene.job(replaces ? "box" : "side/box"))
            let folder = try await test.conflicts(1)[0]
            try await test.answer(folder, replaces ? .replaceFolder : .merge)
            #expect(try await test.end(of: second).state == .completed)
            #expect(try await test.queue.items(of: job)[0].step == (replaces ? .none : .copied))
            #expect(try await scene.near.content("one/X") == own)

            try await test.queue.resume(job)
            if replaces {
                let question = try await test.conflicts(2)[1]
                #expect(question.jobID == job && question.kind == .fileExists)
                try await test.answer(question, .skip)
            }
            #expect(try await test.end(of: job).state == .completed)
        }
        #expect(try await scene.near.content("one/X") == (replaces ? own : nil))
        #expect(
            try await scene.server.tree("to/box")
                == (replaces ? ["X": .file(other)] : ["X": .file(own), "Y": .file(other)]))
    }

    @Test func aFolderInWhichAnotherItemRunsIsNotReplaced() async throws {
        let scene = try await Scene(far: far)
        try await scene.server.make(["to/box/old": .file(other)])
        try await afterACrash(sessions: scene.sessions, itemPerformer: DataPath()) { test in
            let job = try await test.queue.submit(scene.job("one/X", to: "to/box"))
            await scene.waits()
            return job
        } second: { test, job in
            await scene.waits(2)
            let before = try await scene.server.tree()
            let second = try await test.queue.submit(scene.job("side/box"))
            let folder = try await test.conflicts(1)[0]
            try await test.answer(folder, .replaceFolder)
            #expect(try await test.end(of: second).state == .failed)
            #expect(try await test.queue.items(of: second)[0].item.lastError == .replacedIsInUse)
            #expect(try await scene.server.tree() == before)

            scene.mode.update { $0 = .passes }
            #expect(try await test.end(of: job).state == .completed)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(try await test.retry(second).state == .completed)
            #expect(try await scene.server.tree("to/box") == ["Y": .file(other)])
        }
    }
}
