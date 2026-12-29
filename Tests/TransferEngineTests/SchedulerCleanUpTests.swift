import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

extension TransferQueue {
    fileprivate var isCleaningUp: Bool { active.values.contains { $0.cleanUp != nil } }
}

/// Why an item that has written something has no run.
enum ReasonWithoutARun: CaseIterable {
    case paused, waitsForConnection, madeWay
}

/// What an item can have left behind.
enum Trace: CaseIterable {
    case tempName, replacing, upload, bytes, nothing, directory
}

/// What a cancelled item has left at its destination is deleted, and nobody else writes there before that.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SchedulerCleanUp: SchedulerFixtures {
    /// Checks what is the same after every clean-up that has succeeded.
    private func isCleanedUp(_ job: JobID, in test: TestQueue) async throws {
        #expect(await test.queue.wait { $0.isEmpty })
        for item in try await test.queue.items(of: job) {
            #expect(item.item.state == .cancelled)
            #expect(item.tempName == nil)
            #expect(item.step == .none)
            #expect(!item.isDirectPartial)
        }
    }

    // MARK: Without a run

    @Test(arguments: ReasonWithoutARun.allCases)
    func theDestinationIsFreeAfterTheCleanUp(of reason: ReasonWithoutARun) async throws {
        let mayReturn = Watched(false)
        let performer = FakePerformer(
            holds: true, script: savePart, discard: { _ in await mayReturn.wait { $0 } })
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, slots: 1)
            let first = try await test.queue.submit(spec(), items: [file("a", to: far, as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", to: far, as: "x")])
            try await test.items(of: first) { $0[0].tempName != nil }
            let id = try #require(performer.now.starts.first).id

            switch reason {
            case .paused:
                try await test.queue.pause(first)
                await test.passPauseLimit()
                try await test.item(of: first, in: .paused)
                try await test.queue.cancel(first)
            case .waitsForConnection:
                await test.setConnected(false, far, slots: 1)
                performer.fail(id, with: VFSError.connectionLost)
                try await test.item(of: first, in: .waitingForConnection)
                try await test.queue.cancel(first)
                #expect(performer.now.discards.isEmpty)
                await test.setConnected(true, far, slots: 1)
            case .madeWay:
                try await test.queue.submit(spec(.interactive), items: [file("i", to: far)])
                await test.passPauseLimit()
                await performer.started(2)
                try await test.item(of: first, in: .pending)
                try await test.queue.cancel(first)
            }
            await performer.wait { !$0.discards.isEmpty }
            #expect(performer.now.discards.map(\.fileSystem) == [far])
            #expect(performer.now.discards.flatMap(\.items).map(\.tempName) == [.part])
            performer.releaseAll()
            // It has a slot now, if it had none.
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(try await test.queue.names(.pending, of: second) == ["b"])
            // The clean-up is still owed.
            #expect(try await test.queue.items(of: first).map(\.tempName) == [.part])

            mayReturn.update { $0 = true }
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.count == 1)
            try await isCleanedUp(first, in: test)
        }
    }

    @Test(arguments: Trace.allCases)
    func onlyAnItemThatCanHaveLeftSomethingIsCleanedUp(after trace: Trace) async throws {
        let mayReturn = Watched(false)
        let performer = FakePerformer(
            holds: true,
            script: { work in
                var details = ItemDetails(work.item)
                switch trace {
                case .tempName, .directory: details.tempName = .part
                case .replacing: details.step = .replacing
                case .upload: details.isDirectPartial = true
                case .bytes: work.control.bytesDone = 700
                case .nothing: break
                }
                try await work.save(details)
            }, discard: { _ in await mayReturn.wait { $0 } })
        try await withQueue(performer: performer) { test in
            var planned = try file("a")
            planned.action = .moveByRename
            if trace == .directory { planned.kind = .directory }
            let job = try await test.queue.submit(spec(), items: [planned])
            // The start and what the script saves.
            await test.writes.wait { $0 >= 3 }
            try await test.queue.pause(job)
            await test.passPauseLimit()
            try await test.item(of: job, in: .paused)
            try await test.queue.cancel(job)
            let isCleanedUp = trace == .tempName || trace == .replacing || trace == .upload
            if isCleanedUp {
                await performer.wait { !$0.discards.isEmpty }
                // The clean-up is still owed.
                #expect(try await test.queue.items(of: job).map(\.isDirectPartial) == [trace == .upload])
                mayReturn.update { $0 = true }
            } else {
                #expect(await test.queue.isEmpty)
            }
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(performer.now.discards.count == (isCleanedUp ? 1 : 0))
        }
    }

    @Test func theItemsOfAJobAreCleanedUpOneAfterTheOther() async throws {
        let inFlight = Watched((now: 0, most: 0))
        let performer = FakePerformer(
            holds: true, script: savePart,
            discard: { _ in
                inFlight.update { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                for _ in 0..<10 { await Task.yield() }
                inFlight.update { $0.now -= 1 }
            })
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3))
            try await test.items(of: job) { $0.allSatisfy { $0.tempName != nil } }
            try await test.queue.pause(job)
            await test.passPauseLimit(of: 3)
            try await test.items(of: job) { $0.allSatisfy { $0.item.state == .paused } }
            try await test.queue.cancel(job)
            try await isCleanedUp(job, in: test)
            #expect(performer.now.discards.flatMap(\.items).map(\.name) == ["f0", "f1", "f2"])
            #expect(inFlight.value.most == 1)
        }
    }

    // MARK: With a run

    @Test func aRunningItemIsCleanedUpWhenItsTaskHasReturned() async throws {
        let mayReturn = Watched(false)
        let performer = FakePerformer(
            holds: true, onCancel: .ignores, script: savePart, discard: { _ in await mayReturn.wait { $0 } })
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", as: "x")])
            try await test.items(of: first) { $0[0].tempName != nil }
            let id = try #require(performer.now.starts.first).id
            try await test.queue.cancel(first)
            await performer.cancelled(id)
            // Another event does not start it either.
            try await test.queue.submit(spec(), items: [])
            #expect(performer.now.discards.isEmpty)

            performer.fail(id, with: CancellationError())
            await performer.wait { !$0.discards.isEmpty }
            #expect(performer.now.inFlight == 0)
            #expect(performer.now.discards.flatMap(\.items).map(\.tempName) == [.part])
            #expect(try await test.queue.names(.pending, of: second) == ["b"])

            performer.releaseAll()
            mayReturn.update { $0 = true }
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.count == 1)
            try await isCleanedUp(first, in: test)
        }
    }

    @Test func aPerformerThatReturnedNormallyHasLeftNothing() async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores, script: savePart)
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", as: "x")])
            try await test.items(of: first) { $0[0].tempName != nil }
            let id = try #require(performer.now.starts.first).id
            try await test.queue.cancel(first)
            performer.release(id)
            await performer.started(2)
            performer.releaseAll()
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.isEmpty)
            try await isCleanedUp(first, in: test)
        }
    }

    /// The rest of the batch was `running` too.
    @Test func theItemsOfABatchThatWereNotPerformedHaveLeftNothing() async throws {
        let performer = FakePerformer(holds: true, script: savePart)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3, size: 10))
            try await test.items(of: job) { $0[0].tempName != nil }
            #expect(try await test.queue.items(of: job).allSatisfy { $0.item.state == .running })
            try await test.queue.cancel(job)
            try await isCleanedUp(job, in: test)
            #expect(performer.now.discards.flatMap(\.items).map(\.name) == ["f0"])
        }
    }

    /// A move that replaces without an atomic rename. Its step alone says that the old file has to be put back.
    @Test func aMoveCancelledInTheMiddleOfAReplacementIsCleanedUpOnce() async throws {
        let performer = FakePerformer(holds: true) { work in
            var details = ItemDetails(work.item)
            details.step = .replacing
            try await work.save(details)
        }
        try await withQueue(performer: performer) { test in
            var planned = try file("a")
            planned.action = .moveByRename
            let job = try await test.queue.submit(spec(), items: [planned])
            try await test.items(of: job) { $0[0].step == .replacing }
            try await test.queue.cancel(job)
            try await isCleanedUp(job, in: test)
            let discarded = performer.now.discards.flatMap(\.items)
            #expect(discarded.map(\.step) == [.replacing])
            #expect(discarded.map(\.tempName) == [nil])
        }
    }

    @Test func detailsSavedAfterTheCancelReachTheCleanUp() async throws {
        let errors = Recorder<any Error>()
        let mayReturn = Watched(false)
        let renamed = FileName(raw: Data("renamed".utf8))
        let performer = FakePerformer(
            script: { work in
                try await savePart(work)
                // Until the task is cancelled.
                await Watched(0).wait { _ in false }
                var details = ItemDetails(work.item)
                details.tempName = renamed
                details.step = .replacing
                do {
                    try await work.save(details)
                } catch {
                    errors.append(error)
                    throw error
                }
            }, discard: { _ in await mayReturn.wait { $0 } })
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.items(of: job) { $0[0].tempName != nil }
            try await test.queue.cancel(job)
            await performer.wait { !$0.discards.isEmpty }
            #expect(errors.values.count == 1 && errors.values.first is CancellationError)
            let left = try await #require(test.queue.items(of: job).first)
            #expect(left.tempName == renamed)
            #expect(left.step == .replacing)
            #expect(left.item.state == .cancelled)
            #expect(performer.now.discards.flatMap(\.items) == [left])
            mayReturn.update { $0 = true }
            try await isCleanedUp(job, in: test)
        }
    }

    @Test func aSaveForAnItemThatNeedsNoCleanUpOnlyThrows() async throws {
        let errors = Recorder<any Error>()
        let performer = FakePerformer { work in
            // Until the task is cancelled.
            await Watched(0).wait { _ in false }
            do {
                try await savePart(work)
            } catch {
                errors.append(error)
                throw error
            }
        }
        try await withQueue(performer: performer) { test in
            var planned = try file("a")
            planned.action = .delete
            planned.destination = nil
            let job = try await test.queue.submit(spec(), items: [planned])
            await performer.started(1)
            try await test.queue.cancel(job)
            let (items, writes) = try await (test.queue.items(of: job), test.writes.value)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(errors.values.count == 1 && errors.values.first is CancellationError)
            #expect(try await test.queue.items(of: job) == items)
            #expect(test.writes.value == writes)
            #expect(performer.now.discards.isEmpty)
        }
    }

    // MARK: Connections and errors

    @Test func aCleanUpWithoutAConnectionWaitsForIt() async throws {
        let performer = FakePerformer(holds: true, script: savePart)
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", to: far, as: "x")])
            try await test.items(of: first) { $0[0].tempName != nil }
            await test.setConnected(false, far)
            try await test.queue.cancel(first)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            let second = try await test.queue.submit(spec(), items: [file("b", to: far, as: "x")])
            await test.setConnected(true, further)
            #expect(performer.now.discards.isEmpty)
            #expect(await !test.queue.isEmpty)
            #expect(try await test.state(of: first) == .cancelled)

            performer.releaseAll()
            await test.setConnected(true, far)
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.count == 1)
            try await isCleanedUp(first, in: test)
        }
    }

    /// `atOpening`: there is no session for it. Otherwise the call itself fails.
    @Test(arguments: [true, false])
    func aCleanUpThatLosesItsConnectionIsRepeated(atOpening: Bool) async throws {
        let losses = Watched(0)
        let holder = Watched<FakeSessions?>(nil)
        let lose: @Sendable (FileSystemID) throws -> Void = { fileSystem in
            guard losses.value == 0 else { return }
            holder.value?.setStatus(of: fileSystem, isConnected: false)
            losses.update { $0 += 1 }
            throw VFSError.connectionLost
        }
        let sessions = FakeSessions(beforeBrowse: { if atOpening { try lose($0) } })
        holder.update { $0 = sessions }
        let performer = FakePerformer(
            holds: true, script: savePart,
            discard: { item in
                if !atOpening, let destination = item.item.destination { try lose(destination.fileSystem) }
            })
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2, to: far))
            try await test.items(of: job) { $0.allSatisfy { $0.tempName != nil } }
            try await test.queue.cancel(job)
            await losses.wait { $0 == 1 }
            #expect(await test.queue.wait { $0.runs.isEmpty && !$0.isCleaningUp })
            #expect(await Set(test.queue.claims.values.map(\.owner)).count == 2)
            #expect(try await test.queue.items(of: job).map(\.tempName) == [.part, .part])

            await test.setConnected(true, far)
            try await isCleanedUp(job, in: test)
            #expect(performer.now.discards.count == (atOpening ? 2 : 3))
        }
    }

    @Test(arguments: [VFSError.readOnly, VFSError.connectionLost, DatabaseError(code: 1)] as [any Error])
    func aCleanUpThatFailsFreesTheDestinationAndKeepsTheRow(error: any Error) async throws {
        let performer = FakePerformer(holds: true, script: savePart, discard: { _ in throw error })
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", to: far, as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", to: far, as: "x")])
            try await test.items(of: first) { $0[0].tempName != nil }
            try await test.queue.cancel(first)
            await performer.started(2)
            performer.releaseAll()
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.count == 1)
            #expect(try await test.queue.items(of: first).map(\.tempName) == [.part])
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test func aRefusedCancelCleansNothingUp() async throws {
        let performer = FakePerformer(holds: true, script: savePart)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.items(of: job) { $0[0].tempName != nil }
            await test.queue.beforeEachWrite { throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.cancel(job) }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            await test.queue.sessionsChanged()
            #expect(await !test.queue.isCleaningUp)
            #expect(performer.now.discards.isEmpty)
        }
    }

    /// The journal does not know what the performer wanted to do, so nobody acts on it.
    @Test func aRefusedSaveAfterTheCancelCleansNothingUp() async throws {
        let isRefused = Watched(false)
        let errors = Recorder<any Error>()
        let performer = FakePerformer { work in
            try await savePart(work)
            // In a task of its own, whose wait the cancellation does not end.
            await Task { await isRefused.wait { $0 } }.value
            do {
                try await savePart(work)
            } catch {
                errors.append(error)
                throw error
            }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.items(of: job) { $0[0].tempName != nil }
            try await test.queue.cancel(job)
            await test.queue.beforeEachWrite { throw diskFull }
            isRefused.update { $0 = true }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(errors.values.first as? DatabaseError == diskFull)
            await test.queue.sessionsChanged()
            #expect(await !test.queue.isCleaningUp)
            #expect(performer.now.discards.isEmpty)
        }
    }
}
