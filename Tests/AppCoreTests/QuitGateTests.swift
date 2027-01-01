import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

func transferJob(
    _ id: JobID, _ state: JobState, decisions: Int = 0, revision: UInt64 = 0, shown: Bool = true,
    _ operation: JobSpec.Operation = .delete(targets: [])
) -> Job {
    Job(
        id: id, spec: JobSpec(operation: operation, showInQueue: shown), priorityClass: .user, queuePosition: 0,
        groupID: nil, state: state, pauseReason: nil, counters: transferCounters(decisions: decisions),
        createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
        finishedAt: state.isTerminal ? Date(timeIntervalSince1970: 1) : nil, summary: nil, revision: revision)
}

func transferCounters(decisions: Int = 0) -> JobCounters {
    JobCounters(
        expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 100,
        bytesDone: 0, pendingDecisions: decisions)
}

func transferChange(
    _ id: JobID, _ state: JobState, decisions: Int = 0, revision: UInt64, directories: [Location] = []
) -> EngineEvent {
    .jobStateChanged(
        JobStateChange(
            jobID: id, state: state, pauseReason: nil, counters: transferCounters(decisions: decisions),
            changedDirectories: directories, summary: nil, revision: revision))
}

extension TransferQueueModel {
    /// Fills the model with a reply to `listJobs`.
    func load(_ jobs: [Job], from engine: JobEngineDouble) async throws {
        async let loaded: Void = load()
        try await engine.next(.listJobs).reply(.jobs(jobs))
        await loaded
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_QuitGate {
    private enum Call: Equatable {
        case reply(Bool)
        case hide, forward, terminate
    }

    private let engine = JobEngineDouble()
    private let clock = ManualClock()
    private let transfers: TransferQueueModel
    private let gate: QuitGate
    private let calls = Recorder<Call>()
    private let job = UUID()
    private let prompts = PromptQueue()
    private let conflicts: ConflictModel
    private let window = WindowID()
    private let endings = Recorder<Void>()

    init() {
        transfers = TransferQueueModel(engine: engine.engine)
        gate = QuitGate(transfers: transfers, engine: engine.engine, clock: clock)
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
        gate.onEnding = { [endings, prompts] in
            endings.append(())
            prompts.cancelAll()
        }
        gate.onReply = { [calls] in calls.append(.reply($0)) }
        gate.onHideWindows = { [calls] in calls.append(.hide) }
        gate.onBringForward = { [calls] in calls.append(.forward) }
        gate.onTerminate = { [calls] in calls.append(.terminate) }
    }

    private var shutdowns: Int { engine.requests.count { $0 == .prepareShutdown } }

    private func load(_ states: JobState...) async throws {
        try await transfers.load(
            states.enumerated().map { transferJob($0.offset == 0 ? job : UUID(), $0.element) }, from: engine)
    }

    private func change(_ state: JobState, decisions: Int = 0, revision: UInt64) {
        #expect(transfers.receive(transferChange(job, state, decisions: decisions, revision: revision)))
    }

    /// The end of a quit that can no longer be cancelled.
    private func expectEnd(after before: [Call]) async throws {
        let request = try await engine.next(.prepareShutdown)
        try await engine.settle()
        #expect(calls.values == before, "It waits for the reply")
        request.reply(.done)
        try await engine.settle()
        #expect(calls.values == before + [.reply(true)])
        clock.advance(by: .seconds(10))
        try await engine.settle()
        #expect(calls.values == before + [.reply(true)] && shutdowns == 1)
    }

    @Test("The files of previews are removed before the engine shuts down")
    func beforeShutdown() async throws {
        let (removal, end) = AsyncStream.makeStream(of: Never.self)
        gate.beforeShutdown = { for await _ in removal {} }
        #expect(gate.shouldTerminate() == .later)
        try await engine.settle()
        #expect(shutdowns == 0 && calls.values.isEmpty)
        end.finish()
        try await expectEnd(after: [])
    }

    @Test("Files that take long to remove do not keep the engine from shutting down in order")
    func slowRemoval() async throws {
        let (removal, end) = AsyncStream.makeStream(of: Never.self)
        defer { end.finish() }
        gate.beforeShutdown = { for await _ in removal {} }
        #expect(gate.shouldTerminate() == .later)
        try await engine.settle()
        clock.advance(by: .seconds(1))
        try await expectEnd(after: [])
    }

    // MARK: - Without an active job

    @Test("Without a session the app quits at once, and nothing launches the engine")
    func noSession() async throws {
        for status in [EngineStatus.idle, .interrupted, .stopped] {
            engine.status = status
            #expect(gate.shouldTerminate() == .now)
        }
        #expect(endings.values.count == 1, "Exactly once")
        try await engine.settle()
        #expect(engine.requests.isEmpty && calls.values.isEmpty && gate.question == nil)
    }

    @Test("With a session the engine is shut down first, without a question")
    func noActiveJob() async throws {
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.shouldTerminate() == .later, "A second one changes nothing")
        #expect(gate.question == nil && calls.values.isEmpty)
        try await expectEnd(after: [])
    }

    @Test("A refusal of the engine does not hold up the quit")
    func refusal() async throws {
        #expect(gate.shouldTerminate() == .later)
        try await engine.next(.prepareShutdown).fail(.connectionLost)
        try await engine.settle()
        #expect(calls.values == [.reply(true)])
    }

    @Test("Without an answer of the engine the app quits after 5 s, once")
    func noAnswer() async throws {
        #expect(gate.shouldTerminate() == .later)
        let request = try await engine.next(.prepareShutdown)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(4999))
        try await engine.settle()
        #expect(calls.values.isEmpty)
        clock.advance(by: .milliseconds(1))
        try await engine.settle()
        #expect(calls.values == [.reply(true)])
        request.reply(.done)
        try await engine.settle()
        #expect(calls.values == [.reply(true)] && shutdowns == 1)
    }

    @Test("Paused, failed and finished jobs ask nothing")
    func inactiveJobs() async throws {
        try await load(.paused, .failed, .completed, .completedWithErrors, .cancelled)
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question == nil)
        try await expectEnd(after: [])
    }

    @Test("Jobs that nothing can finish ask nothing: the engine is stopped")
    func stoppedEngine() async throws {
        try await load(.running)
        engine.status = .stopped
        transfers.engineChanged(to: .stopped)
        #expect(gate.shouldTerminate() == .now)
        #expect(shutdowns == 0)
    }

    // MARK: - The question

    @Test(
        "With an active job the user has to choose, and the count follows the queue",
        arguments: [
            JobState.queued, .running, .waitingForConnection,
        ])
    func question(state: JobState) async throws {
        try await load(state, .running, .paused)
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question == QuitGate.Question(activeJobs: 2))
        #expect(gate.shouldTerminate() == .later)
        change(.completed, revision: 1)
        #expect(gate.question == QuitGate.Question(activeJobs: 1))
        try await engine.settle()
        #expect(shutdowns == 0 && calls.values.isEmpty)
    }

    @Test("The question stays when the queue becomes idle, and Quit Now still works")
    func idleWhileAsking() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        change(.completed, revision: 1)
        try await engine.settle()
        #expect(gate.question != nil && calls.values.isEmpty && shutdowns == 0)
        gate.choose(.now)
        #expect(gate.question == nil)
        try await expectEnd(after: [])
    }

    @Test("Quit Now shuts the engine down and quits once")
    func quitNow() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        gate.choose(.now)
        #expect(gate.question == nil)
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question == nil, "The end is under way")
        gate.choose(.cancel)
        try await expectEnd(after: [])
    }

    @Test("Quit Now without a session quits without a request")
    func quitNowWithoutASession() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        engine.status = .interrupted
        gate.choose(.now)
        #expect(calls.values.isEmpty, "Not inside the choice")
        try await engine.settle()
        #expect(calls.values == [.reply(true)] && shutdowns == 0)
    }

    @Test("Cancel leaves everything as it was, and the next quit asks again")
    func cancel() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        gate.choose(.cancel)
        #expect(gate.question == nil && !gate.isWaitingToQuit)
        change(.completed, revision: 1)
        try await engine.settle()
        #expect(calls.values == [.reply(false)] && shutdowns == 0)
        change(.running, revision: 2)
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question != nil)
    }

    // MARK: - Quit When Transfers Finish

    private func waitToQuit() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        gate.choose(.whenTransfersFinish)
        #expect(gate.isWaitingToQuit && gate.question == nil)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide] && shutdowns == 0)
    }

    @Test("It quits exactly once when the queue becomes idle", arguments: [JobState.completed, .failed, .paused])
    func whenTransfersFinish(end: JobState) async throws {
        try await waitToQuit()
        change(end, revision: 1)
        #expect(calls.values == [.reply(false), .hide], "In a later turn")
        change(end, revision: 2)
        try await engine.settle()
        change(end, revision: 3)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide, .terminate])
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question == nil)
        try await expectEnd(after: [.reply(false), .hide, .terminate])
    }

    @Test("A queue that is idle already at the choice still quits once, not inside the reply")
    func idleAtTheChoice() async throws {
        try await load(.running)
        #expect(gate.shouldTerminate() == .later)
        change(.completed, revision: 1)
        gate.choose(.whenTransfersFinish)
        #expect(calls.values == [.reply(false), .hide])
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide, .terminate])
    }

    @Test("A job that starts before the termination puts it off")
    func newJob() async throws {
        try await waitToQuit()
        change(.completed, revision: 1)
        change(.running, revision: 2)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide])
        change(.completed, revision: 3)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide, .terminate])
    }

    @Test("Every new decision brings the app forward")
    func decision() async throws {
        try await waitToQuit()
        change(.running, decisions: 1, revision: 1)
        change(.running, decisions: 1, revision: 2)
        #expect(calls.values == [.reply(false), .hide, .forward])
        change(.running, revision: 3)
        change(.running, decisions: 1, revision: 4)
        #expect(calls.values == [.reply(false), .hide, .forward, .forward])
        #expect(gate.isWaitingToQuit)
    }

    @Test("A decision that is open at the choice brings the app forward, or it would wait for ever")
    func openDecision() async throws {
        try await load(.running)
        change(.running, decisions: 1, revision: 1)
        #expect(gate.shouldTerminate() == .later)
        gate.choose(.whenTransfersFinish)
        #expect(calls.values == [.reply(false), .hide, .forward])
    }

    @Test("So does the sixth job that asks, although the summary shows only five")
    func sixthDecision() async throws {
        let asking = (0..<5).map { _ in transferJob(UUID(), .running, decisions: 1) }
        try await transfers.load(asking + [transferJob(job, .running)], from: engine)
        #expect(gate.shouldTerminate() == .later)
        gate.choose(.whenTransfersFinish)
        change(.running, decisions: 1, revision: 1)
        #expect(calls.values == [.reply(false), .hide, .forward, .forward])
    }

    @Test("A queue that has halted brings the app forward once, and it still quits when the jobs have ended")
    func haltedQueue() async throws {
        try await waitToQuit()
        let problem = EngineEvent.queueProblem(.journalUnavailable(.insufficientSpace))
        #expect(transfers.receive(problem))
        #expect(calls.values == [.reply(false), .hide, .forward])
        #expect(transfers.receive(problem))
        #expect(calls.values == [.reply(false), .hide, .forward] && gate.isWaitingToQuit)
        // A new session has opened the queue again.
        transfers.engineChanged(to: .starting)
        change(.completed, revision: 1)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide, .forward, .terminate])
    }

    @Test("So does an engine that no longer tells what the jobs do")
    func unreadableList() async throws {
        try await waitToQuit()
        async let loaded: Void = transfers.load()
        try await engine.next(.listJobs).fail(.timedOut)
        await loaded
        #expect(calls.values == [.reply(false), .hide, .forward] && gate.isWaitingToQuit)
    }

    /// Waits to quit, and the user has asked to quit again.
    private func askAgain() async throws -> [Call] {
        try await waitToQuit()
        #expect(gate.shouldTerminate() == .later)
        #expect(gate.question == QuitGate.Question(activeJobs: 1))
        change(.completed, revision: 1)
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide], "Nothing quits while the question is open")
        change(.running, revision: 2)
        return calls.values
    }

    @Test("Asked again while it waits, Quit Now quits")
    func againNow() async throws {
        let before = try await askAgain()
        gate.choose(.now)
        try await expectEnd(after: before)
    }

    @Test("Asked again while it waits, Cancel brings the app back and it no longer quits")
    func againCancel() async throws {
        let before = try await askAgain()
        gate.choose(.cancel)
        #expect(!gate.isWaitingToQuit)
        change(.completed, revision: 3)
        try await engine.settle()
        #expect(calls.values == before + [.reply(false), .forward] && shutdowns == 0)
    }

    @Test("Asked again while it waits, Quit When Transfers Finish goes on waiting")
    func againWhenTransfersFinish() async throws {
        let before = try await askAgain()
        gate.choose(.whenTransfersFinish)
        try await engine.settle()
        #expect(calls.values == before + [.reply(false), .hide])
        change(.completed, revision: 3)
        try await engine.settle()
        #expect(calls.values == before + [.reply(false), .hide, .terminate])
    }

    // MARK: - With an open question

    private func ask(_ job: JobID) -> Conflict {
        let question = Conflict(
            jobID: job, itemID: 1, kind: .fileExists, source: nil, destination: nil, remaining: 0)
        #expect(transfers.receive(.conflictRaised(question)))
        return question
    }

    private var isAsking: Bool { prompts.prompt(in: window) != nil }

    private func quitWithAQuestion() async throws -> Conflict {
        prompts.windowOpened(window)
        try await load(.running, .running)
        change(.running, decisions: 1, revision: 1)
        let question = ask(job)
        #expect(gate.shouldTerminate() == .later, "A job that waits for a decision holds up the quit")
        #expect(gate.question == QuitGate.Question(activeJobs: 2) && isAsking)
        return question
    }

    @Test("Quit Now with an open question ends once and answers no conflict")
    func nowWithAQuestion() async throws {
        _ = try await quitWithAQuestion()
        #expect(endings.values.isEmpty)
        gate.choose(.now)
        #expect(endings.values.count == 1 && !isAsking, "Before the engine is asked to shut down")
        #expect(gate.shouldTerminate() == .later)
        try await expectEnd(after: [])
        #expect(endings.values.count == 1 && engine.resolutions.isEmpty)
    }

    @Test("Cancel with an open question keeps it and ends nothing")
    func cancelWithAQuestion() async throws {
        _ = try await quitWithAQuestion()
        gate.choose(.cancel)
        try await engine.settle()
        #expect(endings.values.isEmpty && isAsking && engine.resolutions.isEmpty)
    }

    @Test("Waiting to quit brings the windows forward for the question, and the answer lets the app quit")
    func whenTransfersFinishWithAQuestion() async throws {
        let question = try await quitWithAQuestion()
        gate.choose(.whenTransfersFinish)
        #expect(calls.values == [.reply(false), .hide, .forward])
        let other = transfers.order[1]
        #expect(transfers.receive(transferChange(other, .running, decisions: 1, revision: 1)))
        _ = ask(other)
        #expect(calls.values == [.reply(false), .hide, .forward, .forward])
        #expect(endings.values.isEmpty && isAsking)

        conflicts.answer(question, with: .skip, applyToAll: false)
        try await engine.nextResolution().reply(.done)
        change(.completed, revision: 2)
        #expect(transfers.receive(transferChange(other, .completed, revision: 2)))
        try await engine.settle()
        #expect(calls.values == [.reply(false), .hide, .forward, .forward, .terminate])
        #expect(endings.values.isEmpty, "The termination is still to be asked for")
        #expect(gate.shouldTerminate() == .later)
        #expect(endings.values.count == 1)
        try await expectEnd(after: calls.values)
        #expect(endings.values.count == 1)
    }
}
