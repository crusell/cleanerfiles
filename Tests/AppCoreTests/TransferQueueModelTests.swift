import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Observation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
@MainActor
struct Unit_App_TransferQueueModel {
    private let engine = JobEngineDouble()
    private let model: TransferQueueModel
    private nonisolated static let clock = Date(timeIntervalSince1970: 5000)

    init() {
        model = TransferQueueModel(engine: engine.engine, now: { Self.clock })
    }

    // MARK: Values

    private func counters(
        _ done: UInt64 = 0, of total: UInt64 = 100, listed: Bool = true, failed: Int = 0, decisions: Int = 0
    ) -> JobCounters {
        JobCounters(
            expansionComplete: listed, itemsTotal: 10, itemsDone: 0, itemsFailed: failed, itemsSkipped: 0,
            bytesTotal: total, bytesDone: done, pendingDecisions: decisions)
    }

    private func job(
        _ id: JobID = UUID(), _ state: JobState = .queued, _ counters: JobCounters? = nil, revision: UInt64 = 0,
        shown: Bool = true, operation: JobSpec.Operation = .delete(targets: [])
    ) -> Job {
        Job(
            id: id, spec: JobSpec(operation: operation, showInQueue: shown), priorityClass: .user, queuePosition: 0,
            groupID: nil, state: state, pauseReason: nil, counters: counters ?? self.counters(),
            createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
            finishedAt: state.isTerminal ? Date(timeIntervalSince1970: 1) : nil, summary: nil, revision: revision)
    }

    private func change(
        _ id: JobID, _ state: JobState, _ counters: JobCounters? = nil, revision: UInt64,
        directories: [Location] = [], summary: JobSummary? = nil
    ) -> EngineEvent {
        .jobStateChanged(
            JobStateChange(
                jobID: id, state: state, pauseReason: state == .paused ? .user : nil,
                counters: counters ?? self.counters(), changedDirectories: directories, summary: summary,
                revision: revision))
    }

    private func progress(
        _ id: JobID, _ done: UInt64, of total: UInt64 = 100, estimates: Bool = false, speed: Double? = nil,
        seconds: Double? = nil
    ) -> EngineEvent {
        .jobProgress(
            JobProgress(
                jobID: id, bytesDone: done, bytesTotal: total, itemsDone: 0, itemsTotal: 10,
                totalsAreEstimates: estimates, bytesPerSecond: speed, secondsLeft: seconds, runningItems: []))
    }

    private func conflict(_ id: JobID, item: JobItemID, _ kind: ConflictKind = .fileExists) -> EngineEvent {
        .conflictRaised(Conflict(jobID: id, itemID: item, kind: kind, source: nil, destination: nil, remaining: 0))
    }

    private func item(_ id: JobItemID, of job: JobID) -> JobItem {
        JobItem(
            id: id, jobID: job, kind: .file, action: .copy, source: nil, destination: nil, size: 1, bytesDone: 0,
            state: .pending, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false,
            verification: .notRun, warnings: [], previousAttributes: nil)
    }

    /// All that the model says.
    private struct Snapshot: Equatable {
        let order: [JobID]
        let rows: [TransferJob?]
        let totals: TransferTotals
        let problems: [TransferProblem]
        let counts: [Int]
        let isWaiting: Bool
        let hasLoaded: Bool
    }

    private var snapshot: Snapshot {
        Snapshot(
            order: model.order, rows: model.order.map(model.job), totals: model.totals, problems: model.problems,
            counts: TransferFilter.allCases.map(model.count), isWaiting: model.isWaitingForEngine,
            hasLoaded: model.hasLoaded)
    }

    // MARK: Steps

    private func answerList(_ jobs: [Job]) async throws {
        try await engine.next(.listJobs).reply(.jobs(jobs))
        try await engine.settle()
    }

    private func load(_ jobs: [Job]) async throws { try await model.load(jobs, from: engine) }

    /// Sends the command, answers it and waits until it has returned.
    private func command(
        _ request: Request, _ reply: Result<Reply, VFSError> = .success(.done), _ body: @escaping () async -> Void
    ) async throws {
        let task = Task { await body() }
        let call = try await engine.next(request)
        switch reply {
        case .success(let reply): call.reply(reply)
        case .failure(let error): call.fail(error)
        }
        await task.value
    }

    // MARK: Mirroring

    @Test func mirrorsAScriptedSequence() async throws {
        let (a, b) = (UUID(), UUID())
        #expect(engine.requests.isEmpty)
        try await load([job(a), job(b)])
        #expect(model.hasLoaded && model.order == [a, b] && model.count(.active) == 2)

        #expect(model.receive(change(a, .running, revision: 1)))
        #expect(model.receive(progress(a, 50, speed: 10, seconds: 5)))
        #expect(model.job(a)?.job.state == .running && model.job(a)?.fractionDone == 0.5)
        #expect(
            model.totals
                == TransferTotals(
                    activeJobs: 2, fraction: 0.25, bytesPerSecond: 10, secondsLeft: 15, areEstimates: false,
                    needsAttention: false))

        _ = model.receive(change(a, .running, counters(50, decisions: 1), revision: 2))
        _ = model.receive(conflict(a, item: 7, .typeMismatch))
        #expect(model.job(a)?.question == .typeMismatch && model.job(a)?.needsDecision == true)
        #expect(model.totals.needsAttention && model.relevant.map(\.id) == [a, b])

        _ = model.receive(change(a, .paused, counters(60), revision: 3))
        #expect(model.job(a)?.progress == nil && model.job(a)?.question == nil)
        #expect(model.job(a)?.job.pauseReason == .user && model.job(a)?.fractionDone == 0.6)
        #expect(model.jobs(.active) == [b] && model.totals.fraction == 0)

        let summary = JobSummary(warned: 0, frequentErrors: [], warnings: [])
        _ = model.receive(change(a, .failed, counters(60, failed: 1), revision: 4, summary: summary))
        #expect(model.job(a)?.job.summary == summary && model.job(a)?.job.finishedAt == Self.clock)
        #expect(model.jobs(.failed) == [a] && model.totals.needsAttention)
        #expect(!model.receive(progress(a, 99)), "nothing after the end")

        _ = model.receive(change(b, .completed, counters(100), revision: 5))
        #expect(model.jobs(.done) == [b] && model.totals.activeJobs == 0 && model.totals.fraction == nil)
        #expect(engine.listings == 1)
    }

    @Test func totalsAreEstimatesWhileAJobIsListed() async throws {
        let (a, b) = (UUID(), UUID())
        try await load([job(a, .running, counters(listed: false)), job(b)])
        #expect(model.totals.areEstimates && model.job(a)?.totalsAreEstimates == true)
        _ = model.receive(progress(a, 10, estimates: true, speed: 5, seconds: 5))
        #expect(model.totals.areEstimates && model.totals.secondsLeft == nil)
        _ = model.receive(change(a, .running, revision: 1))
        _ = model.receive(progress(a, 10, speed: 5, seconds: 18))
        #expect(!model.totals.areEstimates && model.job(a)?.totalsAreEstimates == false)
    }

    @Test func theTimeLeftOfOneJobIsTheOneOfItsRow() async throws {
        let id = UUID()
        try await load([job(id, .running)])
        _ = model.receive(progress(id, 1_000_000, of: 9_000_000, speed: 3_000_000, seconds: 4))
        #expect(model.totals.secondsLeft == 4 && model.totals.bytesPerSecond == 3_000_000)
    }

    @Test func aJobWithoutBytesIsMeasuredByItems() async throws {
        let id = UUID()
        try await load([job(id, .running, counters(of: 0, failed: 5))])
        #expect(model.job(id)?.fractionDone == 0.5 && model.totals.fraction == 0.5)
    }

    @Test func jobsThatAreNotForTheQueueAreFilteredOut() async throws {
        let (shown, hidden) = (UUID(), UUID())
        try await load([job(shown), job(hidden, .running, shown: false)])
        #expect(model.order == [shown] && model.job(hidden) == nil && model.count(.all) == 1)
        #expect(!model.receive(change(hidden, .running, revision: 1)))
        #expect(!model.receive(progress(hidden, 1)))
        try await engine.settle()
        #expect(model.totals.activeJobs == 1 && engine.listings == 1)
    }

    @Test func relevantHasAtMostFive() async throws {
        let failed = (0..<3).map { _ in job(UUID(), .failed) }
        let active = (0..<3).map { _ in job() }
        let asking = job(UUID(), .paused, counters(decisions: 1))
        try await load(failed + active + [asking])
        #expect(model.relevant.map(\.id) == [asking.id] + active.map(\.id) + [failed[0].id])
    }

    // MARK: Commands change nothing

    @Test func commandsLeaveTheModelAsItWas() async throws {
        let (queued, paused, failed) = (UUID(), UUID(), UUID())
        try await load([job(queued), job(paused, .paused), job(failed, .failed)])
        let before = snapshot
        let model = model
        try await command(.pause(queued)) { await model.pause([queued]) }
        try await command(.resume(paused)) { await model.resume([paused]) }
        try await command(.cancel(queued)) { await model.cancel([queued]) }
        try await command(.retryFailed(failed)) { await model.retryFailed(failed) }
        try await command(.pause(queued)) { await model.pauseAll() }
        try await command(.resume(paused)) { await model.resumeAll() }
        try await engine.settle()
        #expect(snapshot == before && engine.listings == 1)

        // These ask for the list, which alone changes something.
        try await command(.reorder(queued, before: nil)) { await model.reorder(queued, before: nil) }
        try await command(.removeJobs([failed])) { await model.clearCompleted() }
        let spec = JobSpec(operation: .delete(targets: []))
        let submitted = Task { try await model.submit(spec) }
        let new = UUID()
        try await engine.next(.submit(spec)).reply(.jobID(new))
        #expect(try await submitted.value == new)
        try await engine.settle()
        #expect(snapshot == before)
        try await answerList([job(paused, .paused), job(queued), job(failed, .failed)])
        try await answerList([job(paused, .paused), job(queued), job(new)])
        #expect(model.order == [paused, queued, new] && engine.listings == 3)

        _ = model.receive(change(queued, .cancelled, revision: 1))
        #expect(model.job(queued)?.job.state == .cancelled)
    }

    @Test func removeJobsKeepsTheRowsThatTheEngineLeftOut() async throws {
        let (a, b, running) = (UUID(), UUID(), UUID())
        try await load([job(a, .cancelled), job(b, .completed), job(running, .running)])
        let model = model
        try await command(.removeJobs([a, b])) { await model.remove([a, b, running]) }
        try await answerList([job(a, .cancelled), job(running, .running)])
        #expect(model.order == [a, running] && model.job(b) == nil)
    }

    @Test func aFailedCommandIsLoggedWithoutAPathAndAsksForAJobThatIsGone() async throws {
        let id = UUID()
        try await load([job(id)])
        let lines = Recorder<String>()
        model.log = Log(.appCore) { lines.append("\($0)") }
        let before = snapshot
        let model = model
        let path = try VFSPath(components: [name("secret")])
        try await command(.pause(id), .failure(.notFound(path))) { await model.pause([id]) }
        try await engine.settle()
        #expect(snapshot == before && engine.listings == 1)
        #expect(lines.values.count == 1 && !lines.values.joined().contains("secret"))

        try await command(.pause(id), .failure(.other(domain: "EngineService", code: 2, message: ""))) {
            await model.pause([id])
        }
        try await answerList([])
        #expect(model.order.isEmpty)
    }

    @Test func submitThrowsWhatTheEngineSays() async throws {
        let spec = JobSpec(operation: .delete(targets: []))
        let model = model
        let submitted = Task { try await model.submit(spec) }
        try await engine.next(.submit(spec)).fail(.readOnly)
        await #expect(throws: VFSError.readOnly) { try await submitted.value }
        try await engine.settle()
        #expect(engine.listings == 0)
    }

    // MARK: Which is newer

    @Test func anEventBeforeTheReplyToItsSubmitIsKept() async throws {
        try await load([])
        let spec = JobSpec(operation: .delete(targets: []))
        let model = model
        let id = UUID()
        let submitted = Task { try await model.submit(spec) }
        let call = try await engine.next(.submit(spec))
        #expect(model.receive(change(id, .running, revision: 2)))
        #expect(model.receive(change(id, .completed, counters(100), revision: 3)))
        #expect(model.job(id) == nil)
        call.reply(.jobID(id))
        _ = try await submitted.value
        // The reply is older than the events.
        try await answerList([job(id, .queued, revision: 1)])
        #expect(model.job(id)?.job.state == .completed && model.job(id)?.job.finishedAt == Self.clock)
    }

    @Test func anEventThatIsOlderThanTheReplyIsIgnored() async throws {
        let id = UUID()
        try await load([job(id, .completed, counters(100), revision: 9)])
        let before = snapshot
        #expect(!model.receive(change(id, .running, revision: 9)))
        #expect(!model.receive(change(id, .running, revision: 3)))
        #expect(snapshot == before)
    }

    @Test func anEventThatIsNewerThanTheReplyWins() async throws {
        let id = UUID()
        try await load([job(id, revision: 1)])
        let model = model
        let loaded = Task { await model.load() }
        let call = try await engine.next(.listJobs)
        _ = model.receive(change(id, .running, counters(5), revision: 7))
        _ = model.receive(progress(id, 6))
        var listed = job(id, revision: 6)
        listed.queuePosition = 4
        call.reply(.jobs([listed]))
        await loaded.value
        let row = try #require(model.job(id))
        #expect(row.job.state == .running && row.job.counters == counters(5) && row.job.queuePosition == 4)
        #expect(row.progress?.bytesDone == 6)
        #expect(!model.receive(change(id, .queued, revision: 7)))
    }

    @Test func aRemovedJobDoesNotComeBack() async throws {
        let (known, unknown) = (UUID(), UUID())
        try await load([job(known, .completed, revision: 1)])
        _ = model.receive(change(unknown, .completed, revision: 2))
        // An empty reply has no revision. Both events are older than the request.
        try await answerList([])
        #expect(model.order.isEmpty && model.count(.all) == 0 && engine.listings == 2)
        let before = snapshot
        for id in [known, unknown] {
            #expect(!model.receive(change(id, .running, revision: 99)))
            #expect(!model.receive(progress(id, 1)))
            #expect(!model.receive(conflict(id, item: 1)))
        }
        model.engineChanged(to: .starting)
        #expect(!model.receive(change(known, .running, revision: 1)))
        try await engine.settle()
        #expect(snapshot == before && engine.listings == 2)
    }

    @Test func anEventDuringTheRequestSurvivesAnEmptyReply() async throws {
        let (known, new) = (UUID(), UUID())
        try await load([job(known, revision: 1)])
        let model = model
        let loaded = Task { await model.load() }
        let call = try await engine.next(.listJobs)
        _ = model.receive(change(known, .running, revision: 2))
        _ = model.receive(change(new, .running, counters(3), revision: 3))
        call.reply(.jobs([]))
        let second = try await engine.next(.listJobs)
        #expect(model.job(known)?.job.state == .running)
        second.reply(.jobs([job(new, revision: 2)]))
        await loaded.value
        #expect(model.order == [new] && model.job(new)?.job.counters == counters(3))
        try await engine.settle()
        #expect(engine.listings == 3)
    }

    @Test func aBurstOfUnknownJobsAsksTwiceAtMost() async throws {
        let jobs = (0..<50).map { _ in job() }
        for job in jobs { _ = model.receive(change(job.id, .queued, revision: 1)) }
        let first = try await engine.next(.listJobs)
        for job in jobs { _ = model.receive(change(job.id, .running, revision: 2)) }
        first.reply(.jobs(jobs))
        try await answerList(jobs)
        #expect(engine.listings == 2 && model.count(.active) == 50)
        #expect(jobs.allSatisfy { model.job($0.id)?.job.state == .running })
    }

    // MARK: The engine

    @Test func isRebuiltAfterARestartOfTheEngine() async throws {
        let (kept, lost, new) = (UUID(), UUID(), UUID())
        try await load([job(kept, .running, revision: 500), job(lost, .running, revision: 500)])
        _ = model.receive(progress(kept, 50, speed: 10))
        model.engineChanged(to: .interrupted)
        #expect(model.isWaitingForEngine && model.totals.bytesPerSecond == nil && model.job(kept)?.progress == nil)
        #expect(model.job(kept)?.job.state == .running)
        // Asks at once, because a job was not terminal.
        let first = try await engine.next(.listJobs)
        model.engineChanged(to: .starting)
        #expect(model.receive(change(kept, .paused, revision: 1)), "comes before the answer to hello")
        #expect(model.job(kept)?.job.state == .paused)
        model.engineChanged(to: .running(HelloReply(processID: 2)))
        #expect(!model.isWaitingForEngine)
        first.reply(.jobs([job(kept, .paused, revision: 1), job(new, revision: 1)]))
        try await answerList([job(new, revision: 1), job(kept, .paused, revision: 1)])
        #expect(model.order == [new, kept] && model.job(lost) == nil && engine.listings == 3)
        #expect(model.receive(change(kept, .running, revision: 2)))
    }

    @Test func aReplyOfTheOldSessionDoesNotHideTheNewOne() async throws {
        let id = UUID()
        let model = model
        let loaded = Task { await model.load() }
        let old = try await engine.next(.listJobs)
        model.engineChanged(to: .starting)
        model.engineChanged(to: JobEngineDouble.running)
        old.reply(.jobs([job(id, revision: 500)]))
        try await engine.next(.listJobs).reply(.jobs([job(id, revision: 1)]))
        await loaded.value
        #expect(model.receive(change(id, .running, revision: 2)))
    }

    @Test func anEventOfTheOldProcessDoesNotCountInTheNewOne() async throws {
        let id = UUID()
        _ = model.receive(change(id, .running, revision: 500))
        let old = try await engine.next(.listJobs)
        model.engineChanged(to: .starting)
        model.engineChanged(to: JobEngineDouble.running)
        old.fail(.connectionLost)
        try await answerList([job(id, .paused, revision: 1)])
        #expect(model.job(id)?.job.state == .paused)
    }

    @Test func nothingIsAskedOfAnEngineThatCrashedWithoutWork() async throws {
        try await load([job(UUID(), .completed)])
        model.engineChanged(to: .interrupted)
        try await engine.settle()
        #expect(engine.listings == 1)
        for status in [EngineStatus.idle, .starting, .waiting] { model.engineChanged(to: status) }
        try await engine.settle()
        #expect(engine.listings == 1 && model.isWaitingForEngine)
    }

    @Test func revisionsGoOnAfterTheSessionWasRenewed() async throws {
        let id = UUID()
        try await load([job(id, revision: 40)])
        model.engineChanged(to: .idle)
        model.engineChanged(to: .starting)
        model.engineChanged(to: JobEngineDouble.running)
        try await answerList([job(id, revision: 41)])
        #expect(model.receive(change(id, .running, revision: 42)) && model.job(id)?.job.state == .running)
    }

    // MARK: Changed directories

    @Test func directoriesAreReportedWhateverBecomesOfTheEvent() async throws {
        let (known, hidden, removed) = (UUID(), UUID(), UUID())
        try await load([job(removed, .completed)])
        try await load([job(known, revision: 5), job(hidden, shown: false)])
        var reported: [[Location]] = []
        model.onDirectoriesChanged = { reported.append($0) }
        let events: [(JobID, UInt64)] = [(known, 6), (known, 2), (UUID(), 7), (removed, 8), (hidden, 9)]
        for (index, event) in events.enumerated() {
            let folder = try location("folder \(index)")
            #expect(model.receive(change(event.0, .running, revision: event.1, directories: [folder])))
            #expect(reported.last == [folder])
        }
        _ = model.receive(change(known, .paused, revision: 10))
        #expect(reported.count == events.count)
    }

    // MARK: A list that fails

    private let failure = VFSError.other(domain: "TransferEngine", code: 6, message: "")

    private func failList(_ error: VFSError) async throws {
        try await engine.next(.listJobs).fail(error)
        try await engine.settle()
    }

    @Test func aListThatFailsIsNotAskedForByEvents() async throws {
        let id = UUID()
        try await load([job(id, .completed)])
        let model = model
        let loaded = Task { await model.load() }
        let call = try await engine.next(.listJobs)
        // The repeat that this asks for is dropped.
        _ = model.receive(change(UUID(), .running, revision: 1))
        call.fail(failure)
        await loaded.value
        for _ in 0..<100 { _ = model.receive(change(UUID(), .running, revision: 2)) }
        try await engine.settle()
        #expect(engine.listings == 2 && model.order == [id])
        #expect(model.problems == [.listUnavailable(failure)])

        try await command(.removeJobs([id])) { await model.remove([id]) }
        try await failList(failure)
        model.engineChanged(to: JobEngineDouble.running)
        try await failList(failure)
        #expect(model.problems == [.listUnavailable(failure)] && engine.listings == 4)

        let reopened = Task { await model.reopenQueue() }
        try await engine.next(.listJobs).reply(.jobs([job(id, .completed)]))
        await reopened.value
        #expect(model.problems.isEmpty && engine.renewals == 0 && engine.relaunches == 0)
        _ = model.receive(change(UUID(), .running, revision: 3))
        try await answerList([])
        #expect(engine.listings == 6)
    }

    @Test(arguments: [
        (VFSError.connectionLost, EngineStatus.idle), (.connectionLost, JobEngineDouble.running),
        (.cancelled, .idle), (.timedOut, .starting), (.timedOut, .interrupted),
    ])
    func aListThatFailsWithTheSessionIsNoProblem(_ error: VFSError, _ status: EngineStatus) async throws {
        let id = UUID()
        try await load([job(id, .completed)])
        let model = model
        let loaded = Task { await model.load() }
        let call = try await engine.next(.listJobs)
        engine.status = status
        call.fail(error)
        await loaded.value
        #expect(model.problems.isEmpty && model.order == [id])
        engine.status = JobEngineDouble.running
        model.engineChanged(to: JobEngineDouble.running)
        try await answerList([])
        #expect(model.order.isEmpty)
    }

    /// `hello` had no answer, or the session could not be made. The client then has no session and makes none by itself.
    @Test(arguments: [VFSError.timedOut, .other(domain: "EngineClient", code: 0, message: "")])
    func anEngineThatCannotStartIsAProblem(_ error: VFSError) async throws {
        engine.status = .idle
        let model = model
        let loaded = Task { await model.load() }
        try await engine.next(.listJobs).fail(error)
        await loaded.value
        #expect(model.problems == [.listUnavailable(error)] && !model.hasLoaded)

        let reopened = Task { await model.reopenQueue() }
        try await engine.next(.listJobs).reply(.jobs([]))
        await reopened.value
        #expect(model.problems.isEmpty && model.hasLoaded)
    }

    @Test func anEngineThatCrashesBeforeTheFirstReplyIsAskedAgain() async throws {
        let model = model
        let loaded = Task { await model.load() }
        let first = try await engine.next(.listJobs)
        model.engineChanged(to: .interrupted)
        first.fail(.connectionLost)
        try await engine.next(.listJobs).reply(.jobs([]))
        await loaded.value
        #expect(model.hasLoaded && model.problems.isEmpty && engine.listings == 2)
    }

    // MARK: Problems of the queue

    @Test func aReplacedJournalCanAlsoBeUnavailable() async throws {
        try await load([])
        #expect(model.receive(.queueProblem(.journalReplaced(oldJournal: "old"))))
        #expect(model.receive(.queueProblem(.journalUnavailable(.readOnly))))
        #expect(model.receive(.queueProblem(.journalUnavailable(.insufficientSpace))))
        #expect(model.problems == [.journalReplaced(oldJournal: "old"), .journalUnavailable(.insufficientSpace)])

        // The other one explains it.
        let model = model
        let loaded = Task { await model.load() }
        try await engine.next(.listJobs).fail(failure)
        await loaded.value
        #expect(model.problems.count == 2)

        let reopened = Task { await model.reopenQueue() }
        let call = try await engine.next(.listJobs)
        #expect(engine.renewals == 1 && engine.relaunches == 0)
        model.engineChanged(to: .starting)
        #expect(model.problems == [.journalReplaced(oldJournal: "old")])
        model.engineChanged(to: JobEngineDouble.running)
        call.reply(.jobs([]))
        try await engine.next(.listJobs).reply(.jobs([]))
        await reopened.value
        model.dismiss(.journalReplaced(oldJournal: "old"))
        #expect(model.problems.isEmpty)
    }

    @Test func anEngineThatStoppedIsLaunchedAgainByTheUser() async throws {
        try await load([job()])
        engine.status = .stopped
        model.engineChanged(to: .stopped)
        #expect(model.problems == [.engineStopped] && model.isWaitingForEngine)
        try await engine.settle()
        #expect(engine.listings == 1)
        let model = model
        let reopened = Task { await model.reopenQueue() }
        let call = try await engine.next(.listJobs)
        #expect(engine.relaunches == 1 && engine.renewals == 0)
        model.engineChanged(to: .idle)
        #expect(model.problems.isEmpty)
        call.fail(.connectionLost)
        await reopened.value
    }

    // MARK: Questions

    @Test func aRepeatedQuestionIsKeptOnce() async throws {
        let id = UUID()
        try await load([job(id, .running, counters(decisions: 2))])
        _ = model.receive(conflict(id, item: 1, .fileExists))
        _ = model.receive(conflict(id, item: 2, .typeMismatch))
        _ = model.receive(conflict(id, item: 2, .caseCollision))
        #expect(model.job(id)?.question == .caseCollision)
        _ = model.receive(change(id, .running, revision: 1))
        #expect(model.job(id)?.question == nil && model.relevant.first?.needsDecision == false)
        _ = model.receive(change(id, .running, counters(decisions: 1), revision: 2))
        #expect(model.job(id)?.question == nil, "the old ones are gone")
    }

    @Test func aQuestionOfAnUnknownJobIsKept() async throws {
        let id = UUID()
        #expect(model.receive(change(id, .running, counters(decisions: 1), revision: 1)))
        #expect(model.receive(conflict(id, item: 1, .directoryExists)))
        try await answerList([job(id, .running, counters(decisions: 1), revision: 1)])
        #expect(model.job(id)?.question == .directoryExists)
    }

    private func question(
        _ job: JobID, _ item: JobItemID, _ kind: ConflictKind = .fileExists, canResume: Bool = false,
        isAboutOldFile: Bool = false
    ) -> Conflict {
        Conflict(
            jobID: job, itemID: item, kind: kind, source: nil, destination: nil, remaining: 0, canResume: canResume,
            isAboutOldFile: isAboutOldFile)
    }

    private func raise(_ questions: Conflict...) {
        for question in questions { _ = model.receive(.conflictRaised(question)) }
    }

    /// Loads running jobs that each wait for decisions.
    private func loadAsking(_ ids: JobID...) async throws {
        try await load(ids.map { job($0, .running, counters(decisions: 5)) })
    }

    private func request(_ conflict: Conflict, _ decision: ConflictDecision, applyToAll: Bool = false) -> Request {
        .resolveConflict(
            ConflictResolution(
                jobID: conflict.jobID, itemID: conflict.itemID, decision: decision, applyToAll: applyToAll))
    }

    private func resolve(
        _ conflict: Conflict, _ decision: ConflictDecision, applyToAll: Bool = false,
        sends: Bool? = nil, _ reply: Result<Reply, VFSError> = .success(.done)
    ) async throws {
        let model = model
        try await command(request(conflict, decision, applyToAll: sends ?? applyToAll), reply) {
            await model.resolve(conflict, with: decision, applyToAll: applyToAll)
        }
    }

    @Test func openQuestionsAreInTheOrderOfArrivalAndANewerOneTakesThePlace() async throws {
        let (a, b) = (UUID(), UUID())
        try await loadAsking(a, b)
        let (first, second, third) = (question(b, 1), question(a, 1, .typeMismatch), question(b, 2))
        raise(first, second, third)
        #expect(model.openQuestions == [first, second, third])
        let newer = question(b, 1, .caseCollision)
        raise(newer)
        #expect(model.openQuestions == [newer, second, third])
        #expect(model.job(b)?.question == .fileExists, "the one that came last")
    }

    @Test func anAnswerToAQuestionThatIsOutOfDateSendsNothing() async throws {
        let id = UUID()
        try await loadAsking(id)
        let (old, new) = (question(id, 1), question(id, 1, .typeMismatch))
        raise(old, new)
        await model.resolve(old, with: .replace, applyToAll: true)
        await model.resolve(question(id, 2), with: .replace, applyToAll: false)
        #expect(engine.resolutions.isEmpty && model.openQuestions == [new])
    }

    @Test func anAnswerIsSentAndTakesItsQuestionAwayAtOnce() async throws {
        let id = UUID()
        try await loadAsking(id)
        let (one, two, three) = (question(id, 1), question(id, 2, .typeMismatch), question(id, 3))
        raise(one, two, three)
        var changes: [TransferChange] = []
        let owner = NSObject()
        model.observe(owner) { changes.append($0) }
        let model = model
        let answered = Task { await model.resolve(one, with: .keepBoth, applyToAll: false) }
        let call = try await engine.next(request(one, .keepBoth))
        #expect(model.openQuestions == [two, three] && changes == [.jobs([id])])
        call.reply(.done)
        await answered.value
        try await resolve(three, .skip, applyToAll: true)
        #expect(model.openQuestions == [two])
        #expect(model.job(id)?.question == .typeMismatch, "after one of two was answered")
    }

    @Test func applyToAllTakesAwayWhatTheEngineAnswersWithIt() async throws {
        let (id, other) = (UUID(), UUID())
        try await loadAsking(id, other)
        let asked = question(id, 1, .partialExists, canResume: true)
        let same = question(id, 2, .partialExists, canResume: true)
        let cannotResume = question(id, 3, .partialExists)
        let oldFile = question(id, 4, .partialExists, canResume: true, isAboutOldFile: true)
        let otherKind = question(id, 5, .fileExists)
        let otherJob = question(other, 1, .partialExists, canResume: true)
        raise(asked, same, cannotResume, oldFile, otherKind, otherJob)
        #expect(model.remaining(besides: asked) == 2 && model.remaining(besides: otherKind) == 0)
        #expect(model.remaining(besides: oldFile) == 0)
        try await resolve(asked, .resume, applyToAll: true)
        #expect(model.openQuestions == [cannotResume, oldFile, otherKind, otherJob])
    }

    /// The engine has raised them before it got the answer for all, and has answered them with it.
    @Test func aQuestionThatWasOnItsWayGoesWithTheNextStateOfTheJob() async throws {
        let id = UUID()
        try await loadAsking(id)
        raise(question(id, 1), question(id, 2, .directoryExists))
        try await resolve(question(id, 1), .replace, applyToAll: true)
        var asksAgain = question(id, 4)
        asksAgain.rememberedChoice = .replace
        let oldFile = question(id, 5, .partialExists, canResume: true, isAboutOldFile: true)
        raise(question(id, 3), oldFile)
        var answered = JobStateChange(
            jobID: id, state: .running, pauseReason: nil, counters: counters(decisions: 2), changedDirectories: [],
            summary: nil, rememberedChoices: [.fileExists: .replace, .partialExists: .resume], revision: 1)
        #expect(model.receive(.jobStateChanged(answered)))
        #expect(model.openQuestions == [question(id, 2, .directoryExists), oldFile])

        let cannotResume = question(id, 6, .partialExists)
        raise(asksAgain, cannotResume)
        answered.revision = 2
        #expect(model.receive(.jobStateChanged(answered)))
        #expect(model.openQuestions == [question(id, 2, .directoryExists), oldFile, asksAgain, cannotResume])
    }

    @Test func stopAndAnOldFileAreNeverForAll() async throws {
        let id = UUID()
        try await loadAsking(id)
        let (partial, oldFile) = (
            question(id, 1, .partialExists), question(id, 2, .partialExists, isAboutOldFile: true)
        )
        raise(partial, oldFile)
        try await resolve(oldFile, .startOver, applyToAll: true, sends: false)
        #expect(model.openQuestions == [partial])
        raise(oldFile, question(id, 3))
        try await resolve(partial, .stop, applyToAll: true, sends: false)
        #expect(model.openQuestions.isEmpty && model.job(id)?.question == nil)
    }

    @Test func aRefusedResumeComesBackWithoutResume() async throws {
        let id = UUID()
        try await loadAsking(id)
        let (asked, same) = (
            question(id, 1, .partialExists, canResume: true), question(id, 2, .partialExists, canResume: true)
        )
        raise(asked, same)
        try await resolve(asked, .resume, applyToAll: true, .failure(.unsupported(operation: "resolveConflict")))
        #expect(model.openQuestions == [question(id, 1, .partialExists), same])
        #expect(model.job(id)?.question == .partialExists)
    }

    @Test func afterARefusalANewerQuestionAndAJobThatHasEndedStand() async throws {
        let id = UUID()
        try await loadAsking(id)
        let asked = question(id, 1, .partialExists, canResume: true)
        raise(asked)
        let model = model
        let refused = VFSError.unsupported(operation: "resolveConflict")
        let answered = Task { await model.resolve(asked, with: .resume, applyToAll: false) }
        let call = try await engine.next(request(asked, .resume))
        let newer = question(id, 1)
        raise(newer)
        call.fail(refused)
        await answered.value
        #expect(model.openQuestions == [newer])

        let late = Task { await model.resolve(newer, with: .skip, applyToAll: false) }
        let second = try await engine.next(request(newer, .skip))
        _ = model.receive(change(id, .cancelled, revision: 1))
        second.fail(.readOnly)
        await late.value
        #expect(model.openQuestions.isEmpty)
    }

    @Test(arguments: [(VFSError.connectionLost, false), (.cancelled, false), (.readOnly, true)])
    func aFailedAnswerBringsTheQuestionBackUnlessTheSessionIsLost(_ error: VFSError, _ isBack: Bool) async throws {
        let id = UUID()
        try await loadAsking(id)
        let asked = question(id, 1)
        raise(asked)
        try await resolve(asked, .replace, .failure(error))
        #expect(model.openQuestions == (isBack ? [asked] : []))
    }

    @Test func questionsGoWithTheEngineAndComeBackWithNewEvents() async throws {
        let id = UUID()
        try await loadAsking(id)
        let asked = question(id, 1)
        var changes: [TransferChange] = []
        let owner = NSObject()
        model.observe(owner) { changes.append($0) }
        for status in [EngineStatus.interrupted, .starting, .stopped] {
            raise(asked)
            changes = []
            model.engineChanged(to: status)
            #expect(model.openQuestions.isEmpty && model.job(id)?.question == nil, "\(status)")
            #expect(changes.contains(.jobs([id])), "\(status)")
        }
        model.engineChanged(to: .starting)
        model.engineChanged(to: JobEngineDouble.running)
        raise(asked)
        #expect(model.openQuestions == [asked])
    }

    @Test func aQuestionThatComesWhileTheListIsReadSurvivesTheOlderReply() async throws {
        let id = UUID()
        try await load([job(id, .running)])
        let model = model
        let loaded = Task { await model.load() }
        let call = try await engine.next(.listJobs)
        let asked = question(id, 1)
        raise(asked)
        call.reply(.jobs([job(id, .running)]))
        await loaded.value
        #expect(model.openQuestions == [asked] && model.job(id)?.question == .fileExists)
        // This request was sent after the question.
        try await load([job(id, .running, revision: 1)])
        #expect(model.openQuestions.isEmpty && model.job(id)?.question == nil)
    }

    @Test func aQuestionBeforeTheReplyToSubmitWaitsForTheList() async throws {
        try await load([])
        let (window, id) = (WindowID(), UUID())
        let spec = JobSpec(operation: .delete(targets: []))
        let model = model
        let submitted = Task { try await model.submit(spec, from: window) }
        let call = try await engine.nextSubmit()
        #expect(model.isSubmitting)
        let asked = question(id, 1)
        raise(asked)
        #expect(model.openQuestions.isEmpty)
        try await answerList([job(id, .running, counters(decisions: 1))])
        #expect(model.openQuestions == [asked])
        #expect(model.isSubmitting && model.origin(of: id) == nil)
        var changes: [TransferChange] = []
        let owner = NSObject()
        model.observe(owner) { changes.append($0) }
        call.reply(.jobID(id))
        _ = try await submitted.value
        #expect(!model.isSubmitting && model.origin(of: id) == window)
        #expect(changes == [.jobs([id])])
    }

    @Test func theOriginStaysUntilALaterReplyLacksTheJob() async throws {
        let (window, id) = (WindowID(), UUID())
        let model = model
        let loaded = Task { await model.load() }
        let early = try await engine.next(.listJobs)
        let submitted = Task { try await model.submit(JobSpec(operation: .delete(targets: [])), from: window) }
        try await engine.nextSubmit().reply(.jobID(id))
        _ = try await submitted.value
        early.reply(.jobs([]))
        // The submit has asked for another.
        let late = try await engine.next(.listJobs)
        #expect(model.origin(of: id) == window)
        late.reply(.jobs([]))
        await loaded.value
        #expect(model.origin(of: id) == nil)
    }

    @Test func aSubmitThatFailsTellsTheObservers() async throws {
        let model = model
        var changes: [TransferChange] = []
        let owner = NSObject()
        model.observe(owner) { changes.append($0) }
        let spec = JobSpec(operation: .delete(targets: []))
        let submitted = Task { try await model.submit(spec, from: WindowID()) }
        let call = try await engine.nextSubmit()
        #expect(model.isSubmitting && changes.isEmpty)
        call.fail(.readOnly)
        await #expect(throws: VFSError.readOnly) { try await submitted.value }
        #expect(!model.isSubmitting && changes == [.jobs([])])
    }

    // MARK: Items

    @Test func itemsArePaged() async throws {
        let id = UUID()
        try await load([job(id)])
        let model = model
        #expect(model.items(of: id) == nil)
        try await command(
            .jobItems(id, page: 0), .success(.jobItems(JobItemPage(items: [item(1, of: id)], hasMore: true)))
        ) { await model.loadItems(of: id) }
        try await command(
            .jobItems(id, page: 1), .success(.jobItems(JobItemPage(items: [item(2, of: id)], hasMore: false)))
        ) { await model.loadMoreItems(of: id) }
        #expect(model.items(of: id)?.items.map(\.id) == [1, 2] && model.items(of: id)?.hasMore == false)
        let count = engine.requests.count
        await model.loadMoreItems(of: id)
        #expect(engine.requests.count == count)
        model.forgetItems(of: id)
        #expect(model.items(of: id) == nil)
    }

    @Test func itemsAreReadAgainAfterRetryAndAtTheEnd() async throws {
        let id = UUID()
        try await load([job(id, .failed)])
        let model = model
        try await command(
            .jobItems(id, page: 0), .success(.jobItems(JobItemPage(items: [item(1, of: id)], hasMore: true)))
        ) { await model.loadItems(of: id) }
        let more = Task { await model.loadMoreItems(of: id) }
        let stale = try await engine.next(.jobItems(id, page: 1))

        try await command(.retryFailed(id)) { await model.retryFailed(id) }
        try await engine.next(.jobItems(id, page: 0)).reply(
            .jobItems(JobItemPage(items: [item(5, of: id)], hasMore: false)))
        try await until { model.items(of: id)?.items.map(\.id) == [5] }
        stale.reply(.jobItems(JobItemPage(items: [item(2, of: id)], hasMore: false)))
        await more.value
        #expect(model.items(of: id)?.items.map(\.id) == [5])

        _ = model.receive(change(id, .completed, revision: 1))
        let last = try await engine.next(.jobItems(id, page: 0))
        model.forgetItems(of: id)  // collapsed meanwhile
        last.reply(.jobItems(JobItemPage(items: [item(5, of: id)], hasMore: false)))
        try await engine.settle()
        #expect(model.items(of: id) == nil)
    }

    // MARK: Observers

    @Test func observersHearWhatHasChanged() async throws {
        let id = UUID()
        var changes: [TransferChange] = []
        var owner: NSObject? = NSObject()
        model.observe(owner!) { changes.append($0) }
        try await load([job(id, .running)])
        #expect(changes == [.structure, .jobs([id])])
        changes = []
        try await load([job(id, .running, revision: 8)])
        #expect(changes.isEmpty, "only the revision is new")

        let isInvalidated = Atomic(false)
        withObservationTracking {
            _ = model.order
            _ = model.count(.active)
            _ = model.needsDecision
        } onChange: {
            isInvalidated.store(true, ordering: .relaxed)
        }
        _ = model.receive(progress(id, 1))
        #expect(changes == [.jobs([id])] && !isInvalidated.load(ordering: .relaxed))
        owner = nil
        _ = model.receive(progress(id, 2))
        #expect(changes.count == 1)
    }

    // MARK: Cost

    @Test func oneProgressEventVisitsOneJob() async throws {
        let jobs = (0..<5000).map { _ in job(UUID(), .running) }
        try await load(jobs)
        let before = model.visitedJobs
        _ = model.receive(progress(jobs[2500].id, 50, speed: 7))
        #expect(model.visitedJobs == before + 1)
        #expect(model.totals.activeJobs == 5000 && model.totals.bytesPerSecond == 7)
    }

    @Test func theTotalsEqualAFullCountAfterManyEvents() async throws {
        var random = SplitMix(state: 20)
        let jobs = (0..<40).map { _ in job() }
        try await load(jobs)
        for step in 1...4000 {
            let id = jobs[Int.random(in: 0..<jobs.count, using: &random)].id
            let done = UInt64.random(in: 0...120, using: &random)
            if Bool.random(using: &random) {
                _ = model.receive(
                    progress(
                        id, done, estimates: Bool.random(using: &random),
                        speed: Bool.random(using: &random) ? Double(done) : nil, seconds: Double(done % 4)))
            } else {
                let counters = counters(
                    done, listed: Bool.random(using: &random), decisions: Int.random(in: 0...1, using: &random))
                _ = model.receive(
                    change(id, JobState.allCases.randomElement(using: &random)!, counters, revision: UInt64(step)))
            }
            if step % 100 == 0 { try expectFullCount() }
        }
    }

    private func expectFullCount() throws {
        let rows = try model.order.map { try #require(model.job($0)) }
        let active = rows.filter(\.isActive)
        let speeds = active.compactMap { $0.progress?.bytesPerSecond }
        let done = active.map { Double($0.progress?.bytesDone ?? $0.job.counters.bytesDone) }.reduce(0, +)
        let total = Double(active.count * 100)
        #expect(model.totals.activeJobs == active.count)
        #expect(model.totals.fraction == (active.isEmpty ? nil : min(1, done / total)))
        #expect(model.totals.bytesPerSecond == (speeds.isEmpty ? nil : speeds.reduce(0, +)))
        #expect(model.totals.areEstimates == active.contains(where: \.totalsAreEstimates))
        #expect(model.jobs(.active) == active.map(\.id))
        #expect(
            model.jobs(.failed)
                == rows.filter { [.failed, .completedWithErrors].contains($0.job.state) }.map(\.id))
        #expect(model.jobs(.done) == rows.filter { [.completed, .cancelled].contains($0.job.state) }.map(\.id))
        let asking = rows.filter(\.needsDecision)
        #expect(model.totals.needsAttention == (!asking.isEmpty || model.count(.failed) > 0))
        #expect(model.relevant.filter(\.needsDecision).map(\.id) == asking.prefix(5).map(\.id))
        // The sums that only the time left shows.
        var sums = TransferSums()
        for row in rows { sums += TransferSums(row) }
        #expect(model.totals == sums.totals(needsAttention: model.totals.needsAttention))
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }

    // MARK: Folders

    @Test func knowsTheFoldersThatAJobUses() throws {
        let volume = try location("Volumes", "Stick")
        let inside = try location("Volumes", "Stick", "a")
        let outside = try location("Volumes", "Stick 2", "a")
        let archived = try location("b", in: .archive(container: inside))
        func uses(_ operation: JobSpec.Operation) -> Bool {
            TransferJob(job(operation: operation)).uses(volume)
        }
        #expect(uses(.copy(sources: [SourceRef(location: outside)], destinationDirectory: volume)))
        #expect(uses(.move(sources: [SourceRef(location: inside)], destinationDirectory: outside)))
        #expect(uses(.copy(sources: [SourceRef(location: archived)], destinationDirectory: outside)))
        #expect(uses(.trash(targets: [outside, inside])))
        #expect(uses(.createSymlink(links: [SymlinkSpec(at: inside, target: "x")])))
        #expect(!uses(.copy(sources: [SourceRef(location: outside)], destinationDirectory: outside)))
        #expect(!uses(.delete(targets: [try location("Volumes", "Stick", in: .connection(UUID()))])))
    }
}
