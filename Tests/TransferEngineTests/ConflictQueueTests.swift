import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

extension TransferQueue {
    fileprivate func listerWaitsForRoom(_ job: JobID) -> Bool {
        active[job]?.expansion?.isWaitingForRoom == true
    }

    /// Looks many times, so that a lister that starts again and again is seen.
    fileprivate func listerStaysAway(_ job: JobID) async -> Bool {
        for _ in 0..<1000 {
            if active[job]?.lister != nil { return false }
            await Task.yield()
        }
        return true
    }

    fileprivate func hasListedAll(_ job: JobID) throws -> Bool {
        try journal.pendingDirectories(of: job).isEmpty
            && journal.jobs().first { $0.job.id == job }?.job.counters.expansionComplete == true
    }
}

/// How often something was seen, by name.
private typealias Counts = Watched<[String: Int]>

extension Watched<[String: Int]> {
    fileprivate func count(_ name: String) { update { $0[name, default: 0] += 1 } }
}

/// The states, the events, the answers and what they do to the rest of the job and to the queue.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsQueue: SchedulerFixtures {
    /// A performer whose items with these names find them taken.
    private func taken(
        _ names: Set<String>, _ kind: ConflictKind = .fileExists, holds: Bool = false,
        before: @escaping @Sendable (ItemWork) async throws -> Void = { _ in }
    ) -> FakePerformer {
        FakePerformer(holds: holds) { work in
            try await before(work)
            if work.phase == .start, names.contains(work.item.name) { try findNameTaken(kind, work) }
        }
    }

    private func folder(_ name: String, _ children: [TreeNode]) -> TreeNode { TreeNode(name, .directory(children)) }

    private func isEmpty(_ test: TestQueue) async -> Bool { await test.queue.wait { $0.isEmpty } }

    // MARK: The rest goes on

    /// The files run one by one, or as a batch.
    @Test(arguments: [10, 1 << 20] as [UInt64])
    func aJobWithAPendingDecisionKeepsRunningItsOtherItems(size: UInt64) async throws {
        try await withQueue(performer: taken(["f1"])) { test in
            let job = try await test.queue.submit(spec(), items: files(4, size: size))
            let conflict = try await test.conflicts(1)[0]
            // Another job wants the name that waits.
            let other = try await test.queue.submit(spec(), items: [file("g", as: "f1")])
            #expect(try await test.end(of: other).state == .completed)

            let items = try await test.items(of: job) { items in items.count { $0.item.state == .done } == 3 }
            #expect(items.map(\.item.state) == [.done, .needsDecision, .done, .done])
            #expect(items[1].item.conflict == .init(kind: .fileExists, decision: nil))
            #expect(
                conflict
                    == Conflict(
                        jobID: job, itemID: items[1].item.id, kind: .fileExists, source: incoming,
                        destination: existing, remaining: 0, sourceLocation: items[1].item.source,
                        destinationLocation: items[1].item.destination))
            let now = try #require(try await test.queue.jobs().first { $0.id == job })
            #expect(now.state == .running)
            #expect(now.counters.pendingDecisions == 1)

            try await test.answer(conflict, .replace)
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.pendingDecisions == 0)
            #expect(end.counters.itemsDone == 4)
            #expect(try await test.queue.items(of: job)[1].item.conflict?.decision == .replace)
            #expect(test.conflicts.value.count == 1)
            #expect(await isEmpty(test))
        }
    }

    enum Moment: CaseIterable { case beforeTheListing, whileTheListerWaitsForRoom }
    enum Ending: CaseIterable { case merge, skip, cancel, mergeInAPause }

    /// More items wait below the first folder than the lister may add.
    @Test(arguments: Moment.allCases, Ending.allCases)
    func anUndecidedFolderDoesNotStopTheLister(moment: Moment, ending: Ending) async throws {
        let entries = 10_600
        let mayList = Watched(moment != .beforeTheListing)
        let mayAsk = Watched(moment == .beforeTheListing)
        let listings = Counts([:])
        let source = HookedFileSystem(
            wrapped: try await memory([
                folder("a", (0..<entries).map { small("a\($0)") }), folder("b", (0..<600).map { small("b\($0)") }),
                folder("c", [small("c0")]),
            ]),
            beforeBatch: { directory, number in
                guard number == 0, let name = directory.components.last?.display else { return }
                listings.count(name)
                if name == "a" { await mayList.wait { $0 } }
            })
        let performer = taken(["a"], .directoryExists) { work in
            if work.item.name == "a", work.phase == .start { await mayAsk.wait { $0 } }
        }
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a", "b", "c"))
            if moment == .whileTheListerWaitsForRoom {
                #expect(await test.queue.wait { $0.listerWaitsForRoom(job) })
                #expect(listings.value == ["a": 1])
                mayAsk.update { $0 = true }
            }
            let conflict = try await test.conflicts(1)[0]
            mayList.update { $0 = true }

            // Before the answer.
            await performer.wait { state in
                state.events.count { if case .ended(let item) = $0 { item.phase == .finish } else { false } } == 2
            }
            #expect(await test.queue.wait { $0.listerWaitsForDecision(job) && $0.runs.isEmpty })
            let before = try await test.queue.jobs()[0]
            #expect(before.state == .running)
            #expect(before.counters.itemsDone == 603)
            #expect(before.counters.pendingDecisions == 1)
            #expect(!before.counters.expansionComplete)
            let started = Set(performer.now.starts.map(\.name))
            #expect(started.count == 604)
            #expect(!started.contains { $0.hasPrefix("a") && $0 != "a" })

            // Nothing but the answer starts the lister again.
            let counted = listings.value
            #expect(counted["b"] == 1 && counted["c"] == 1)
            await test.setConnected(true, further)
            #expect(await test.queue.listerStaysAway(job))
            #expect(listings.value == counted)

            if ending == .mergeInAPause { try await test.queue.pause(job) }
            switch ending {
            case .merge, .mergeInAPause: try await test.answer(conflict, .merge)
            case .skip: try await test.answer(conflict, .skip)
            case .cancel: try await test.answer(conflict, .stop)
            }
            if ending == .mergeInAPause {
                #expect(await test.queue.listerStaysAway(job))
                #expect(performer.now.starts.count == 606)
                try await test.queue.resume(job)
            }

            let end = try await test.end(of: job)
            #expect(await isEmpty(test))
            #expect(test.conflicts.value.count == 1)
            let items = try await test.queue.items(of: job)
            #expect(end.counters.itemsTotal == items.count)
            #expect(Set(items.map(\.item.source)).count == items.count)
            #expect(items.allSatisfy { $0.item.state.isTerminal })
            switch ending {
            case .merge, .mergeInAPause:
                #expect(end.state == .completed)
                #expect(items.count == entries + 604)
                #expect(end.counters.itemsDone == items.count)
                #expect(try await test.queue.hasListedAll(job))
                let files = performer.now.starts.filter { $0.phase == .start && $0.item.item.kind == .file }
                #expect(files.count == entries + 601)
                #expect(Set(files.map(\.id)).count == files.count)
            case .skip:
                #expect(end.state == .completed)
                #expect(end.counters.itemsDone == 603)
                #expect(end.counters.itemsSkipped == items.count - 603)
                #expect(try await test.queue.hasListedAll(job))
            case .cancel:
                #expect(end.state == .cancelled)
                #expect(end.counters.itemsDone == 603)
            }
        }
    }

    /// The items below the folder have their connections, but they cannot start.
    @Test func aJobWaitsForItsConnectionAlsoWithAnUndecidedFolder() async throws {
        let here = try await memory([folder("a", [small("x")])])
        let away = try await memory([small("y")], id: far)
        let mayAsk = Watched(false)
        let performer = taken(["a"], .directoryExists) { work in
            if work.item.name == "a" { await mayAsk.wait { $0 } }
            if work.item.name == "y" { await Watched(0).wait { _ in false } }
        }
        try await withQueue(sessions: FakeSessions([here, away]), performer: performer) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("a")), SourceRef(location: .at("y", on: far))],
                        destinationDirectory: .at("in"))))
            try await test.items(of: job) { $0.count == 3 }
            mayAsk.update { $0 = true }
            let conflict = try await test.conflicts(1)[0]
            await test.setConnected(false, far)
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(await test.queue.wait { $0.runs.isEmpty })
            try await test.queue.resume(job)
            await test.changes.wait { $0.last?.state == .waitingForConnection }
            #expect(try await test.state(of: job) == .waitingForConnection)

            // The answer does not need that connection.
            try await test.answer(conflict, .merge)
            try await test.items(of: job) { items in items.count { $0.item.state == .done } == 2 }
            try await test.queue.cancel(job)
            #expect(await isEmpty(test))
        }
    }

    // MARK: What a question says

    @Test func aQuestionSaysWhereBothAreAlsoBelowAFolder() async throws {
        let memory = try await fromAndTo()
        for root in ["from", "to"] {
            try await memory.createDirectory(try path(root + "/folder"))
            try await memory.put(Data(root.utf8), at: root + "/folder/file")
        }
        try await withDataPath(memory) { test in
            let folder = try Location.at("to")
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: try .at("from/folder"))], destinationDirectory: folder)))
            let first = try await test.conflicts(1)[0]
            #expect(first.sourceLocation == (try .at("from/folder")))
            #expect(first.destinationLocation == (try .at("to/folder")))
            try await test.answer(first, .merge)
            let nested = try await test.conflicts(2)[1]
            #expect(nested.sourceLocation == (try .at("from/folder/file")))
            #expect(nested.destinationLocation == (try .at("to/folder/file")))
            #expect(!nested.isAboutOldFile)
            try await test.queue.cancel(job)
        }
    }

    // MARK: Apply to all

    @Test func anAnswerForAllIsRememberedPerJobAndPerKind() async throws {
        let mayGoOn = Watched(false)
        let performer = FakePerformer { work in
            switch work.item.name.first {
            case "e": try findNameTaken(.fileExists, work)
            case "m": try findNameTaken(.typeMismatch, work)
            default: break
            }
            if work.item.name == "late" {
                await mayGoOn.wait { $0 }
                try findNameTaken(.fileExists, work)
            }
        }
        try await withQueue(runningItems: 8, performer: performer) { test in
            let first = try await test.queue.submit(
                spec(), items: ["e0", "e1", "e2", "m0", "late"].map { try file($0) })
            let second = try await test.queue.submit(spec(), items: [file("e3")])
            let conflicts = try await test.conflicts(5)
            let ofFiles = conflicts.filter { $0.kind == .fileExists && $0.jobID == first }
            #expect(Set(ofFiles.map(\.remaining)) == [0, 1, 2])
            #expect(conflicts.filter { $0.kind == .typeMismatch }.map(\.remaining) == [0])
            #expect(conflicts.filter { $0.jobID == second }.map(\.remaining) == [0])

            let asked = try #require(ofFiles.first)
            try await test.answer(asked, .replaceIfNewer, applyToAll: true)
            try await test.items(of: first) { items in items.count { $0.item.state == .done } == 3 }
            mayGoOn.update { $0 = true }
            // It had started before the answer.
            let items = try await test.items(of: first) { $0[4].item.state == .done }
            #expect(items.map(\.item.state) == [.done, .done, .done, .needsDecision, .done])
            let answer = JobItem.ItemConflict(kind: .fileExists, decision: .replaceIfNewer)
            let open = JobItem.ItemConflict(kind: .typeMismatch, decision: nil)
            #expect(items.map(\.item.conflict) == [answer, answer, answer, open, answer])
            #expect(test.conflicts.value.count == 5)
            #expect(try await test.queue.rememberedChoices(of: first) == [.fileExists: .replaceIfNewer])
            #expect(try await test.queue.rememberedChoices(of: second) == [:])
            #expect(try await test.queue.names(.needsDecision, of: second) == ["e3"])

            for conflict in conflicts where conflict.jobID == second || conflict.kind == .typeMismatch {
                try await test.answer(conflict, .replace)
            }
            #expect(try await test.end(of: first).state == .completed)
            #expect(try await test.end(of: second).state == .completed)
            // For one item only.
            #expect(try await test.queue.rememberedChoices(of: second) == [:])
            #expect(await isEmpty(test))
        }
    }

    /// `b1` starts after the answer, in a run that started before it.
    @Test func eachItemOfABatchKnowsTheChoicesOfItsOwnStart() async throws {
        let mayGoOn = Watched(false)
        let performer = taken(["a", "b1"]) { work in
            if work.item.name == "b0" { await mayGoOn.wait { $0 } }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(
                spec(), items: [file("a")] + ["b0", "b1"].map { try file($0, size: 10) })
            let conflict = try await test.conflicts(1)[0]
            await performer.wait { $0.starts.contains { $0.name == "b0" } }
            try await test.answer(conflict, .replace, applyToAll: true)
            mayGoOn.update { $0 = true }
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count { $0.name == "b1" } == 1)
        }
    }

    @Test func aSkipForAllSkipsTheOpenConflicts() async throws {
        try await withQueue(performer: taken(["f0", "f1", "f2"])) { test in
            let job = try await test.queue.submit(spec(), items: files(4))
            let conflicts = try await test.conflicts(3)
            try await test.answer(conflicts[1], .skip, applyToAll: true)
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsSkipped == 3)
            #expect(await isEmpty(test))
        }
    }

    @Test func stopIsNeverRemembered() async throws {
        try await withQueue(performer: taken(["f0", "f1"])) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            let conflicts = try await test.conflicts(2)
            try await test.answer(conflicts[0], .stop, applyToAll: true)
            #expect(try await test.end(of: job).state == .cancelled)
            #expect(try await test.queue.rememberedChoices(of: job) == [:])
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.cancelled, .cancelled])
            #expect(test.performer.now.discards.isEmpty)
            #expect(await isEmpty(test))
        }
    }

    /// Such as a move whose two sides turn out to be one file: `replace` does not help it.
    @Test func aPerformerThatIsNotContentWithTheChoiceAsksTheUser() async throws {
        let isContent = Watched(false)
        let performer = FakePerformer { work in
            if work.item.name == "f0" { return try findNameTaken(.fileExists, work) }
            if !isContent.value {
                throw ConflictOutcome.ask(.fileExists, source: incoming, destination: existing)
            }
        }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            try await test.answer(try await test.conflicts(2)[0], .replace, applyToAll: true)
            // With the choice it was tried once more.
            let again = try await test.conflicts(3)[2]
            #expect(try await test.queue.names(.needsDecision, of: job) == ["f1"])
            isContent.update { $0 = true }
            try await test.answer(again, .replace)
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    /// The journal does not keep the entries of a question, so the item has to look again.
    @Test func aPausedJobOfAnEarlierQueueAsksAgain() async throws {
        try await withQueues(restarts: true, endsAtRest: false, performer: taken(["f0"])) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            _ = try await test.conflicts(1)
            try await test.queue.pause(job)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.needsDecision])
            return job
        } second: { test, job in
            try await test.queue.resume(job)
            let conflict = try await test.conflicts(1)[0]
            #expect(conflict.jobID == job && conflict.kind == .fileExists && conflict.remaining == 0)
            let end = try await test.end(of: job) { try await test.answer(conflict, .skip) }
            #expect(end.state == .completed && end.counters.itemsSkipped == 1)
        }
    }

    // MARK: The journal first

    @Test func theJournalHasEachChangeBeforeAnythingFollows() async throws {
        /// What had happened at each write.
        let seen = Watched<[[Int]]>([])
        let performer = taken(["f0"])
        try await withQueue(performer: performer) { test in
            await test.queue.beforeEachWrite {
                seen.update { $0.append([performer.now.starts.count, test.conflicts.value.count]) }
            }
            let job = try await test.queue.submit(spec(), items: files(1))
            let conflict = try await test.conflicts(1)[0]
            // The new job, the start and the question.
            #expect(seen.value == [[0, 0], [0, 0], [1, 0]])
            try await test.answer(conflict, .replace, applyToAll: true)
            #expect(try await test.end(of: job).state == .completed)
            // The answer and the second start.
            #expect(seen.value.dropFirst(3).prefix(2) == [[1, 1], [1, 1]])
        }
    }

    @Test func aRefusedQuestionHaltsTheQueueWithoutAnEvent() async throws {
        let mayAsk = Watched(false)
        let performer = taken(["f0"]) { _ in await mayAsk.wait { $0 } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            await test.queue.beforeEachWrite { throw diskFull }
            mayAsk.update { $0 = true }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(test.conflicts.value.isEmpty)
            #expect(try await test.queue.names(.running, of: job) == ["f0"])
            await #expect(throws: diskFull) { try await test.queue.raiseConflictsAgain() }
        }
    }

    @Test func aRefusedAnswerHaltsTheQueueAndStartsNothing() async throws {
        try await withQueue(performer: taken(["f0"])) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            let conflict = try await test.conflicts(1)[0]
            await test.queue.beforeEachWrite { throw diskFull }
            for _ in 0..<2 {
                await #expect(throws: diskFull) { try await test.answer(conflict, .replace, applyToAll: true) }
            }
            #expect(try await test.queue.names(.needsDecision, of: job) == ["f0"])
            #expect(try await test.queue.rememberedChoices(of: job) == [:])
            #expect(test.performer.now.starts.count == 1)
        }
    }

    // MARK: Answers that change nothing

    @Test func anAnswerThatDoesNotFitTheKindChangesNothing() async throws {
        try await withQueue(performer: taken(["f0"], .caseCollision)) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            let conflict = try await test.conflicts(1)[0]
            let before = (try await test.queue.items(of: job), test.writes.value)
            for decision in [
                ConflictDecision.replace, .replaceIfNewer, .merge, .replaceFolder, .resume, .startOver,
            ] {
                await #expect(throws: VFSError.unsupported(operation: "resolveConflict")) {
                    try await test.answer(conflict, decision, applyToAll: true)
                }
            }
            #expect(try await test.queue.items(of: job) == before.0)
            #expect(test.writes.value == before.1)
            #expect(try await test.queue.rememberedChoices(of: job) == [:])
            try await test.answer(conflict, .skip)
            #expect(try await test.end(of: job).counters.itemsSkipped == 1)
        }
    }

    @Test func aLateOrRepeatedAnswerChangesNothing() async throws {
        let performer = taken(["f0"], holds: true)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            let conflict = try await test.conflicts(1)[0]
            try await test.answer(conflict, .replace)
            await performer.started(3)
            let writes = test.writes.value
            try await test.answer(conflict, .skip, applyToAll: true)
            // One that never waited, and one that does not exist.
            for item in [conflict.itemID + 1, 99] {
                var other = conflict
                other.itemID = item
                try await test.answer(other, .skip)
            }
            #expect(test.writes.value == writes)
            performer.releaseAll()
            #expect(try await test.end(of: job).counters.itemsDone == 2)
            #expect(await isEmpty(test))
            try await test.answer(conflict, .skip)
            #expect(try await test.queue.names(.done, of: job) == ["f0", "f1"])

            var unknown = conflict
            unknown.jobID = UUID()
            await #expect(throws: JournalError.unknownJob(unknown.jobID)) { try await test.answer(unknown, .skip) }
        }
    }

    // MARK: Pause and cancel

    @Test(arguments: [ConflictDecision.replace, .skip])
    func anAnswerInAPausedJobWaitsForTheResume(decision: ConflictDecision) async throws {
        try await withQueue(performer: taken(["f0", "f1"])) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            let conflicts = try await test.conflicts(2)
            try await test.queue.pause(job)
            try await test.answer(conflicts[0], decision)
            #expect(try await test.state(of: job) == .paused)
            #expect(test.performer.now.starts.count == 2)

            try await test.queue.resume(job)
            // One question is still open (transfers.md section 2.4).
            #expect(try await test.state(of: job) == .running)
            try await test.answer(conflicts[1], decision)
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsSkipped == (decision == .skip ? 2 : 0))
            #expect(await isEmpty(test))
        }
    }

    /// The performer has decided, and the run still closes its session.
    @Test(arguments: [ConflictDecision?.none, .skip, .keepBoth], [true, false])
    func aCommandBeforeTheRunHasEnded(choice: ConflictDecision?, isPause: Bool) async throws {
        let isClosing = Watched(false)
        let mayClose = Watched(false)
        let sessions = FakeSessions(onClose: { _, _ in
            isClosing.update { $0 = true }
            await mayClose.wait { $0 }
        })
        let performer = FakePerformer { work in
            guard work.item.name == "a", work.item.item.resultPath == nil else { return }
            switch choice {
            case .skip: throw ConflictOutcome.skip(warning: "code")
            case .keepBoth: throw ConflictOutcome.rename(to: try Location.at("to/x 2").path)
            default: try findNameTaken(.fileExists, work)
            }
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            await isClosing.wait { $0 }
            if isPause { try await test.queue.pause(job) } else { try await test.queue.cancel(job) }
            #expect(test.conflicts.value.isEmpty)
            mayClose.update { $0 = true }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            if isPause {
                let item = try #require(try await test.queue.items(of: job).first).item
                switch choice {
                case .skip:
                    #expect(item.state == .skipped)
                    #expect(item.warnings == ["code"])
                case .keepBoth:
                    #expect(item.state == .paused)
                    #expect(try item.resultPath == Location.at("to/x 2").path)
                default:
                    #expect(item.state == .needsDecision)
                    try await test.answer(try await test.conflicts(1)[0], .replace)
                }
                try await test.queue.resume(job)
                #expect(try await test.end(of: job).state == .completed)
            } else {
                #expect(try await test.state(of: job) == .cancelled)
                #expect(test.conflicts.value.isEmpty)
                #expect(performer.now.discards.isEmpty)
            }
            #expect(await isEmpty(test))
        }
    }

    /// The item is asked again when it is performed again.
    @Test func aStopOutweighsAConflict() async throws {
        let mayAsk = Watched(false)
        let performer = taken(["f0"]) { _ in await mayAsk.wait { $0 } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            try await test.queue.pause(job)
            mayAsk.update { $0 = true }
            let item = try await test.item(of: job, in: .paused)
            #expect(item.item.conflict == nil)
            #expect(test.conflicts.value.isEmpty)
            try await test.queue.resume(job)
            try await test.answer(try await test.conflicts(1)[0], .replace)
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    // MARK: Folders

    @Test func aFolderWhoseListingFailsFailsAChildThatWaits() async throws {
        let mayFail = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory([folder("a", [small("x"), small("y")])], listBatchSize: 1),
            beforeBatch: { directory, number in
                guard number == 1 else { return }
                await mayFail.wait { $0 }
                throw VFSError.permissionDenied(directory)
            })
        try await withQueue(sessions: FakeSessions([source]), performer: taken(["x"])) { test in
            let job = try await test.queue.submit(copy("a"))
            let conflict = try await test.conflicts(1)[0]
            mayFail.update { $0 = true }
            #expect(try await test.end(of: job).state == .failed)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.item.state) == [.failed, .failed])
            #expect(items[1].item.lastError == items[0].item.lastError)
            try await test.answer(conflict, .replace)
            #expect(await isEmpty(test))
        }
    }

    /// The question comes up while the folder is being listed, and is answered by the user or by the policy.
    @Test(arguments: [true, false])
    func aSkippedFolderSkipsEverythingBelowIt(byPolicy: Bool) async throws {
        let mayGoOn = Watched(false)
        let mayAsk = Watched(false)
        // `b` is found after `sub` and before `y`.
        let source = HookedFileSystem(
            wrapped: try await memory(
                [folder("a", [folder("sub", [small("deep")]), small("x"), small("y")]), folder("b", [small("z")])],
                listBatchSize: 1),
            beforeBatch: { directory, number in
                if number == 2, directory.components.last?.display == "a" { await mayGoOn.wait { $0 } }
            })
        let performer = FakePerformer { work in
            guard work.item.name == "a", work.phase == .start else { return }
            await mayAsk.wait { $0 }
            if byPolicy { throw ConflictOutcome.skip(warning: nil) }
            try findNameTaken(.directoryExists, work)
        }
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a", "b"))
            try await test.items(of: job) { $0.count >= 3 }
            mayAsk.update { $0 = true }
            if !byPolicy { try await test.answer(try await test.conflicts(1)[0], .skip) }
            let skipped = try await test.items(of: job) { items in items.contains { $0.item.state == .skipped } }
            // In one transaction.
            #expect(skipped.filter { $0.name != "b" }.allSatisfy { $0.item.state == .skipped })
            mayGoOn.update { $0 = true }

            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsDone == 2)
            let items = try await test.queue.items(of: job)
            #expect(end.counters.itemsSkipped == items.count - 2)
            #expect(end.counters.itemsTotal == items.count)
            #expect(!items.contains { $0.name == "deep" })
            #expect(Set(performer.now.starts.map(\.name)) == ["a", "b", "z"])
            #expect(try await test.queue.hasListedAll(job))
            #expect(await isEmpty(test))
        }
    }

    /// `sub` and one of its files are known when the folder gets its name, and the other is not.
    @Test func whatIsBelowAFolderFollowsItsNewName() async throws {
        let mayGoOn = Watched(false)
        let mayAsk = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory(
                [folder("a", [folder("sub", [small("deep"), small("late")])]), folder("b", [])], listBatchSize: 1),
            beforeBatch: { directory, number in
                if number == 1, directory.components.last?.display == "sub" { await mayGoOn.wait { $0 } }
            })
        let performer = taken(["a"], .directoryExists) { work in
            if work.item.name == "a", work.phase == .start { await mayAsk.wait { $0 } }
        }
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a", "b"))
            try await test.items(of: job) { $0.count == 4 }
            mayAsk.update { $0 = true }
            try await test.answer(try await test.conflicts(1)[0], .keepBoth)
            let renamed = try await test.items(of: job) { $0[0].item.resultPath != nil }
            #expect(try renamed[2].item.destination == .at("in/a 2/sub", on: far))
            #expect(try renamed[3].item.destination?.path.parent == Location.at("in/a 2/sub").path)
            mayGoOn.update { $0 = true }

            #expect(try await test.end(of: job).state == .completed)
            let items = try await test.queue.items(of: job)
            #expect(try items[0].item.destination == .at("in/a", on: far))
            #expect(try items[0].target == .at("in/a 2", on: far))
            let files = items.filter { $0.item.kind == .file }
            #expect(Set(files.map(\.name)) == ["deep", "late"])
            for file in files { #expect(try file.item.destination == .at("in/a 2/sub/\(file.name)", on: far)) }
            // The performer is given the new places.
            let starts = performer.now.starts.filter { $0.name != "a" && $0.name != "b" }
            for start in starts {
                #expect(start.item.item.destination?.path.components.dropFirst().first?.display == "a 2")
            }
            #expect(await isEmpty(test))
        }
    }

    // MARK: Claims

    /// Finds the name of the destination taken, and goes on with the second one.
    @Sendable private static func keepsBoth(_ work: ItemWork) throws {
        guard work.item.item.resultPath == nil, let path = work.item.item.destination?.path,
            path.components.last?.display == "x"
        else { return }
        throw ConflictOutcome.rename(to: try Location.at("to/x 2").path)
    }

    @Test func twoItemsWithTheSameNewNameTakeTurns() async throws {
        let performer = FakePerformer(holds: true, script: Self.keepsBoth)
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("p", as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("q", as: "x")])
            // Each to find its name taken, and one with the new name.
            await performer.started(3)
            #expect(await test.queue.wait { $0.runs.count == 1 })
            #expect(performer.now.inFlight == 1)
            let ids = [first, second]
            var states: [JobItem.State] = []
            for id in ids { states += try await test.queue.items(of: id).map(\.item.state) }
            #expect(Set(states) == [.running, .pending])
            performer.releaseAll()
            for id in ids { #expect(try await test.end(of: id).state == .completed) }
            #expect(performer.now.starts.count == 4)
            #expect(await isEmpty(test))
        }
    }

    @Test func theClaimsOfAnItemMoveWithItsName() async throws {
        let performer = FakePerformer(holds: true, script: Self.keepsBoth)
        try await withQueue(performer: performer) { test in
            let renamed = try await test.queue.submit(spec(), items: [file("p", as: "x")])
            await performer.started(2)
            // The old name is free, and the new one is not.
            let old = try await test.queue.submit(spec(), items: [file(".x.cfmpart")])
            let new = try await test.queue.submit(spec(), items: [file("x 2")])
            let part = try await test.queue.submit(spec(), items: [file(".x 2.cfmpart")])
            try await test.item(of: old, in: .running)
            #expect(try await test.queue.names(.pending, of: new) == ["x 2"])
            #expect(try await test.queue.names(.pending, of: part) == [".x 2.cfmpart"])

            performer.release(try #require(performer.now.starts.first).id)
            #expect(try await test.end(of: renamed).state == .completed)
            try await test.item(of: new, in: .running)
            performer.releaseAll()
            for job in [old, new, part] { #expect(try await test.end(of: job).state == .completed) }
            #expect(await isEmpty(test))
        }
    }

    /// Its temporary file is still there, and is deleted by a cancel. Nobody else may have made one of that name.
    @Test func anItemThatWaitsWithATemporaryFileKeepsItsClaims() async throws {
        let performer = FakePerformer { work in
            guard work.item.name == "a" else { return }
            try await savePart(work)
            try findNameTaken(.fileExists, work)
        }
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            let conflict = try await test.conflicts(1)[0]
            let second = try await test.queue.submit(spec(), items: [file("b", as: "x")])
            #expect(try await test.queue.names(.pending, of: second) == ["b"])
            try await test.answer(conflict, .stop)
            #expect(try await test.end(of: first).state == .cancelled)
            #expect(try await test.end(of: second).state == .completed)
            #expect(performer.now.discards.flatMap(\.items).map(\.tempName) == [.part])
            #expect(await isEmpty(test))
        }
    }

    @Test(arguments: [("Readme", "README"), ("caf\u{E9}", "cafe\u{301}"), ("Readme", ".README.cfmpart")])
    func twoSpellingsOfOneNameTakeTurns(_ one: String, _ other: String) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: one)])
            let second = try await test.queue.submit(spec(), items: [file("b", as: other)])
            await performer.started(1)
            #expect(try await test.queue.names(.pending, of: second) == ["b"])
            #expect(performer.now.starts.count == 1)
            performer.releaseAll()
            #expect(try await test.end(of: first).state == .completed)
            #expect(try await test.end(of: second).state == .completed)
            #expect(await isEmpty(test))
        }
    }

    // MARK: Siblings

    private struct Collision: Sendable, Equatable {
        var ignoringCase: Bool
        var ignoringForm: Bool
    }

    /// Asks for each file, as if every name were taken. The key is the source.
    private func judge(
        _ answers: Watched<[String: Collision]>, before: @escaping @Sendable (ItemWork) async throws -> Void = { _ in }
    ) -> FakePerformer {
        FakePerformer { work in
            guard work.phase == .start, work.item.item.kind == .file else { return }
            try await before(work)
            let collision = Collision(
                ignoringCase: try await work.collidesWithSibling(true),
                ignoringForm: try await work.collidesWithSibling(false))
            let path = work.item.item.source?.path.components.map(\.display).joined(separator: "/") ?? ""
            answers.update { $0[path] = collision }
        }
    }

    private let none = Collision(ignoringCase: false, ignoringForm: false)
    private let onlyCase = Collision(ignoringCase: true, ignoringForm: false)
    private let form = Collision(ignoringCase: true, ignoringForm: true)

    @Test(arguments: [10, 1 << 20] as [UInt64])
    func theLaterOfTwoSiblingsCollides(size: UInt64) async throws {
        let answers = Watched<[String: Collision]>([:])
        try await withQueue(performer: judge(answers)) { test in
            let names = ["README", "other", "readme", "caf\u{E9}", "cafe\u{301}", "ReadMe"]
            let items =
                try names.enumerated().map { try file("s\($0)", as: $1, size: size) }
                // Equal names are no collision, and another job is none of its business.
                + [file("s6", as: "other", size: size)]
            let job = try await test.queue.submit(spec(), items: items)
            #expect(try await test.end(of: job).state == .completed)
            #expect(
                answers.value == [
                    "from/s0": none, "from/s1": none, "from/s2": onlyCase, "from/s3": none, "from/s4": form,
                    "from/s5": onlyCase, "from/s6": none,
                ])
            let next = try await test.queue.submit(spec(), items: [file("t", as: "readme")])
            #expect(try await test.end(of: next).state == .completed)
            #expect(answers.value["from/t"] == none)
            #expect(await isEmpty(test))
        }
    }

    /// The first file of the folder has ended before the second is found.
    @Test func siblingsInAFolderCollideAlsoWhenTheFirstHasLongEnded() async throws {
        let answers = Watched<[String: Collision]>([:])
        let source = HookedFileSystem(
            wrapped: try await memory(
                [folder("a", [small("README"), small("readme")]), folder("b", [small("Readme")])], listBatchSize: 1),
            beforeBatch: { directory, number in
                if number == 1, directory.components.last?.display == "a" { await answers.wait { !$0.isEmpty } }
            })
        try await withQueue(sessions: FakeSessions([source]), performer: judge(answers)) { test in
            let job = try await test.queue.submit(copy("a", "b"))
            #expect(try await test.end(of: job).state == .completed)
            let items = try await test.queue.items(of: job)
            let inFolder = items.filter { $0.parentItemID == items[0].item.id }
            #expect(inFolder.count == 2)
            #expect(answers.value["a/\(inFolder[0].name)"] == none)
            #expect(answers.value["a/\(inFolder[1].name)"] == onlyCase)
            #expect(answers.value["b/Readme"] == none)
            #expect(await isEmpty(test))
        }
    }

    /// The first file waits for its answer while the second one takes the name.
    @Test func theFirstSiblingCollidesOnlyIfItWasOvertaken() async throws {
        let answers = Watched<[String: Collision]>([:])
        let performer = judge(answers) { work in
            if work.item.name == "s0" { try findNameTaken(.fileExists, work) }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: [file("s0", as: "README"), file("s1", as: "readme")])
            let conflict = try await test.conflicts(1)[0]
            try await test.items(of: job) { $0[1].item.state == .done }
            #expect(answers.value == ["from/s1": onlyCase])
            try await test.answer(conflict, .replace)
            #expect(try await test.end(of: job).state == .completed)
            #expect(answers.value["from/s0"] == onlyCase)
        }
    }

    @Test func aSiblingWithAnotherNameIsInNobodysWay() async throws {
        let answers = Watched<[String: Collision]>([:])
        let performer = judge(answers) { work in
            guard work.item.name == "s0", work.item.item.resultPath == nil else { return }
            throw ConflictOutcome.rename(to: try Location.at("to/README 2").path)
        }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(
                spec(), items: [file("s0", as: "README"), file("s1", as: "readme"), file("s2", as: "readme 2")])
            #expect(try await test.end(of: job).state == .completed)
            // The first one is judged by the name that it has now: nobody before it has that.
            #expect(answers.value["from/s0"] == none)
            #expect(answers.value["from/s1"] == none)
            #expect(answers.value["from/s2"] == none)
        }
    }

    /// More names than are read in one step.
    @Test func aSiblingIsFoundAmongVeryMany() async throws {
        let answers = Watched<[Bool]>([])
        let count = 2 * SiblingNames.step + 10
        // Only one asks: each that does would read on.
        let performer = FakePerformer { work in
            guard work.item.name == "f\(count - 1)" else { return }
            let answer = try await work.collidesWithSibling(true)
            answers.update { $0.append(answer) }
        }
        try await withQueue(performer: performer) { test in
            var items = try files(count, size: 10)
            items[count - 1].destination = try .at("to/F\(count - 2)")
            let job = try await test.queue.submit(spec(), items: items)
            #expect(try await test.end(of: job).state == .completed)
            #expect(answers.value == [true])
        }
    }

    // MARK: Connections

    /// The folder is not listed yet when the question comes up.
    @Test func aLostConnectionWithdrawsTheQuestion() async throws {
        let mayList = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory([folder("a", [small("x")])]), beforeBatch: { _, _ in await mayList.wait { $0 } })
        try await withQueue(sessions: FakeSessions([source]), performer: taken(["a"], .directoryExists)) { test in
            let job = try await test.queue.submit(copy("a"))
            let first = try await test.conflicts(1)[0]
            mayList.update { $0 = true }
            #expect(await test.queue.wait { $0.listerWaitsForDecision(job) })

            await test.setConnected(false, far)
            await test.changes.wait { $0.last?.state == .waitingForConnection }
            // The source is there, so the lister goes on.
            try await test.items(of: job) { $0.count == 2 }
            #expect(await test.queue.wait { (try? $0.hasListedAll(job)) == true })
            let withdrawn = try await test.queue.jobs()[0]
            #expect(withdrawn.counters.pendingDecisions == 0)
            #expect(try await test.queue.names(.pending, of: job) == ["a", "x"])
            // The sheet is closed, but its answer can be on its way.
            try await test.answer(first, .skip)
            #expect(test.conflicts.value.count == 1)

            await test.setConnected(true, far)
            let second = try await test.conflicts(2)[1]
            #expect(second == first)
            try await test.answer(second, .merge)
            #expect(try await test.end(of: job).counters.itemsDone == 2)
            #expect(await isEmpty(test))
        }
    }

    /// The connection is lost between the look at the destination and the end of the run.
    @Test func aQuestionWithoutAConnectionIsNotAsked() async throws {
        let sessions = FakeSessions()
        let isLost = Watched(false)
        let performer = taken(["f0"]) { _ in
            guard !isLost.value else { return }
            isLost.update { $0 = true }
            sessions.setStatus(of: farOfConflicts, isConnected: false)
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: [file("f0", to: farOfConflicts)])
            try await test.item(of: job, in: .waitingForConnection)
            #expect(test.conflicts.value.isEmpty)
            await test.setConnected(true, farOfConflicts)
            try await test.answer(try await test.conflicts(1)[0], .replace)
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    @Test func everyOpenQuestionIsRaisedAgainOnce() async throws {
        try await withQueue(performer: taken(["f0", "f1"])) { test in
            let first = try await test.queue.submit(spec(), items: files(2))
            let second = try await test.queue.submit(spec(), items: [file("f0", as: "g")])
            let before = try await test.conflicts(3)
            try await test.queue.raiseConflictsAgain()
            let again = try await test.conflicts(6).dropFirst(3)
            #expect(Set(again.map(\.itemID)) == Set(before.map(\.itemID)))
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(test.conflicts.value.count == 6)
            for conflict in again { try await test.answer(conflict, .replace) }
            for job in [first, second] { #expect(try await test.end(of: job).state == .completed) }
            #expect(await isEmpty(test))
        }
    }

    // MARK: Skipped children

    /// Records what the finish of each folder is told.
    private func finishes(
        _ told: Watched<[String: Bool]>, _ start: @escaping @Sendable (ItemWork) throws -> Void = { _ in }
    ) -> FakePerformer {
        FakePerformer { work in
            if work.phase == .start { return try start(work) }
            told.update { $0[work.item.name] = work.hasSkippedChildren }
        }
    }

    private func move(_ paths: String...) throws -> JobSpec {
        JobSpec(
            operation: .move(
                sources: try paths.map { SourceRef(location: try .at($0)) },
                destinationDirectory: try .at("in", on: far)))
    }

    /// `fails` is a file next to the skipped one, or in the folder above it.
    @Test(arguments: [nil, "y", "z"])
    func aFolderIsToldOfSkippedChildren(fails: String?) async throws {
        let told = Watched<[String: Bool]>([:])
        let source = try await memory([
            folder("a", [folder("b", [small("x"), small("y")]), small("z"), folder("full", [small("w")])])
        ])
        let performer = finishes(told) { work in
            if work.item.name == "x" { throw ConflictOutcome.skip(warning: nil) }
            if work.item.name == fails { throw VFSError.readOnly }
        }
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(move("a"))
            #expect(try await test.end(of: job).state == (fails == nil ? .completed : .completedWithErrors))
            #expect(told.value == ["a": fails == nil, "b": fails != "y", "full": false])
            #expect(await isEmpty(test))
        }
    }

    /// The lister skips a link that the destination cannot hold, and says so when it hands it over.
    @Test func aChildThatWasSkippedFromTheStartCounts() async throws {
        let told = Watched<[String: Bool]>([:])
        var withoutLinks = Capabilities.inMemoryDefault
        withoutLinks.symlinks = false
        let source = try await memory([folder("a", [TreeNode("link", .symlink(target: "x")), small("x")])])
        let destination = try await memory([], id: far).view(capabilities: withoutLinks)
        try await withQueue(sessions: FakeSessions([source, destination]), performer: finishes(told)) { test in
            let job = try await test.queue.submit(move("a"))
            #expect(try await test.end(of: job).counters.itemsSkipped == 1)
            #expect(told.value == ["a": true])
        }
    }
}

/// For the scripts of performers, which are made before the suite can be used.
private let farOfConflicts = FileSystemID.connection(UUID())
