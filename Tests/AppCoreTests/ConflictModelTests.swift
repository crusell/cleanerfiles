import EngineProtocol
import Testing
import VFS

@testable import AppCore

/// Two main windows, `second` in front of `first`, and a queue that the test fills.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ConflictModel {
    private let engine = JobEngineDouble()
    private let transfers: TransferQueueModel
    private let prompts = PromptQueue()
    private let conflicts: ConflictModel
    private let job = JobID()
    private let other = JobID()
    private let item: JobItemID = 1
    private let first = WindowID()
    private let second = WindowID()
    private let spec = JobSpec(operation: .delete(targets: []), showInQueue: true)

    init() {
        transfers = TransferQueueModel(engine: engine.engine)
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
    }

    private func openWindows() {
        prompts.windowOpened(first)
        prompts.windowOpened(second)
        prompts.windowBecameFront(second)
    }

    private func load(_ jobs: JobID...) async throws {
        try await transfers.load(jobs.map { transferJob($0, .running, decisions: 1) }, from: engine)
    }

    @discardableResult private func raise(
        _ job: JobID, _ item: JobItemID, _ kind: ConflictKind = .fileExists, remaining: Int = 0, old: Bool = false
    ) -> Conflict {
        let conflict = Conflict(
            jobID: job, itemID: item, kind: kind, source: nil, destination: nil, remaining: remaining,
            isAboutOldFile: old)
        _ = transfers.receive(.conflictRaised(conflict))
        return conflict
    }

    private func shown(_ window: WindowID) -> Conflict? {
        guard case .conflict(let conflict) = prompts.prompt(in: window)?.content else { return nil }
        return conflict
    }

    private func change(_ id: JobID, _ state: JobState, decisions: Int = 1, revision: UInt64) {
        _ = transfers.receive(transferChange(id, state, decisions: decisions, revision: revision))
    }

    @Test(
        "A conflict goes to the window that submitted the job, whichever reply comes first",
        arguments: [true, false])
    func submittingWindow(listFirst: Bool) async throws {
        openWindows()
        let submitted = Task { try await transfers.submit(spec, from: first) }
        let submit = try await engine.next(.submit(spec))
        let question = raise(job, item)
        let list = try await engine.next(.listJobs)
        let jobs = Reply.jobs([transferJob(job, .running, decisions: 1)])
        if listFirst {
            list.reply(jobs)
            try await until { !transfers.openQuestions.isEmpty }
            #expect(shown(first) == nil && shown(second) == nil, "Held back while the submit is under way")
            submit.reply(.jobID(job))
        } else {
            submit.reply(.jobID(job))
            _ = try await submitted.value
            #expect(shown(first) == nil && shown(second) == nil, "The job is not known yet")
            list.reply(jobs)
        }
        try await until { shown(first) != nil }
        #expect(shown(first) == question && shown(second) == nil)
        #expect(conflicts.job(of: question)?.id == job)
        _ = try await submitted.value
    }

    @Test("It goes to the frontmost window if the submitting one is closed")
    func closedOrigin() async throws {
        openWindows()
        let submitted = Task { try await transfers.submit(spec, from: first) }
        try await engine.next(.submit(spec)).reply(.jobID(job))
        _ = try await submitted.value
        prompts.windowClosed(first)
        try await engine.next(.listJobs).reply(.jobs([transferJob(job, .running, decisions: 1)]))
        raise(job, item)
        try await until { shown(second) != nil }
    }

    @Test("The question of an edited file waits for Resolve, and still counts")
    func editedFile() async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item, .remoteChanged)
        #expect(shown(first) == nil && shown(second) == nil && transfers.totals.needsAttention)
        conflicts.resolve(job, in: first)
        #expect(shown(first) == question)
        conflicts.putAside(job)
        #expect(shown(first) == nil)
    }

    @Test("Thousands of questions of one job do not make each event slow")
    func manyQuestions() async throws {
        openWindows()
        try await load(job)
        let clock = ContinuousClock()
        let time = clock.measure {
            for number in 1...10_000 {
                raise(job, JobItemID(number))
                change(job, .running, decisions: number, revision: UInt64(number))
            }
        }
        #expect(time < .seconds(20), "A scan of all questions for each event takes minutes")
        #expect(shown(second)?.itemID == 1)
        #expect(transfers.openQuestions.map(\.itemID) == Array(1...10_000))
    }

    @Test("An answer that fails does not take the place of the question that is shown since")
    func failedAnswer() async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item)
        let next = raise(job, 2)
        conflicts.answer(question, with: .skip, applyToAll: false)
        let call = try await engine.nextResolution()
        #expect(shown(second) == next)
        call.fail(.readOnly)
        try await until { transfers.openQuestions == [question, next] }
        #expect(shown(second) == next)
    }

    @Test("With no window open the attention state is set, and the prompt appears when a window opens")
    func noWindow() async throws {
        try await load(job)
        #expect(!conflicts.needsAttention)
        let question = raise(job, item)
        #expect(conflicts.needsAttention)
        prompts.windowOpened(first)
        #expect(shown(first) == question && !conflicts.needsAttention)
    }

    @Test("Skip on a conflict that names the file answers that item only")
    func skip() async throws {
        openWindows()
        try await load(job)
        let location = try location("left", "report.txt")
        let question = Conflict(
            jobID: job, itemID: item, kind: .fileExists, source: nil, destination: nil, remaining: 1,
            destinationLocation: location)
        _ = transfers.receive(.conflictRaised(question))
        let next = raise(job, 2)
        #expect(shown(second)?.destinationLocation == location)
        #expect(conflicts.remaining(besides: question) == 1)

        conflicts.answer(question, with: .skip, applyToAll: false)
        try await engine.nextResolution().reply(.done)
        #expect(engine.resolutions == [.init(jobID: job, itemID: item, decision: .skip, applyToAll: false)])
        #expect(shown(second) == next)
    }

    @Test("A failed submit of another window releases a held question")
    func failedSubmit() async throws {
        openWindows()
        try await load(job)
        let submitted = Task { try await transfers.submit(spec, from: first) }
        let submit = try await engine.next(.submit(spec))
        let question = raise(job, item)
        #expect(shown(first) == nil && shown(second) == nil)
        submit.fail(.readOnly)
        _ = await submitted.result
        #expect(shown(second) == question && shown(first) == nil)
    }

    @Test("A later submit does not hide a shown question")
    func laterSubmit() async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item)
        #expect(shown(second) == question)
        let submitted = Task { try await transfers.submit(spec, from: first) }
        let submit = try await engine.next(.submit(spec))
        change(job, .running, revision: 1)
        #expect(shown(second) == question)
        submit.fail(.readOnly)
        _ = await submitted.result
        #expect(shown(second) == question)
    }

    @Test("A newer question for the same item replaces the shown one, and the old answer sends nothing")
    func replaced() async throws {
        openWindows()
        try await load(job)
        let old = raise(job, item)
        let new = raise(job, item, .typeMismatch)
        #expect(shown(second) == new)
        conflicts.answer(old, with: .replace, applyToAll: false)
        try await engine.settle()
        #expect(engine.resolutions.isEmpty && shown(second) == new)
    }

    @Test("Apply to all leaves other kinds, questions about old files and other jobs alone")
    func applyToAll() async throws {
        openWindows()
        try await load(job, other)
        let question = raise(job, item, .partialExists)
        raise(job, 3, .partialExists)
        let kind = raise(job, 4)
        let old = raise(job, 5, .partialExists, old: true)
        let foreign = raise(other, 6, .partialExists)
        #expect(conflicts.remaining(besides: question) == 1)
        #expect(conflicts.remaining(besides: old) == 0)
        conflicts.answer(question, with: .skip, applyToAll: true)
        try await engine.nextResolution().reply(.done)
        #expect(transfers.openQuestions == [kind, old, foreign])
        #expect(shown(second) == kind)
    }

    @Test("Loss of the engine closes the prompt, and the question comes back with the next session")
    func lostEngine() async throws {
        openWindows()
        try await load(job)
        raise(job, item)
        conflicts.putAside(job)
        transfers.engineChanged(to: .interrupted)
        #expect(shown(second) == nil && !conflicts.needsAttention)
        transfers.engineChanged(to: .starting)
        transfers.engineChanged(to: JobEngineDouble.running)
        try await engine.next(.listJobs).reply(.jobs([transferJob(job, .running, decisions: 1)]))
        try await engine.settle()
        #expect(shown(second) == nil, "The engine has not asked again")
        let question = raise(job, item)
        #expect(shown(second) == question, "Putting aside does not outlast the session")
        #expect(engine.resolutions.isEmpty)
    }

    @Test("A question that was put aside waits until Resolve, and goes to that window")
    func putAside() async throws {
        openWindows()
        try await load(job, other)
        raise(job, item)
        conflicts.putAside(job)
        #expect(shown(second) == nil)
        #expect(!conflicts.needsAttention)
        let newer = raise(job, item, .typeMismatch)
        #expect(shown(second) == nil, "A newer question stays aside too")
        let foreign = raise(other, 7)
        #expect(shown(second) == foreign, "Other jobs are asked")

        conflicts.resolve(job, in: first)
        #expect(shown(first) == newer && shown(second) == foreign)
        try await engine.settle()
        #expect(engine.resolutions.isEmpty)
    }

    @Test("Resolve puts the questions of its job before other conflicts")
    func resolveComesFirst() async throws {
        openWindows()
        try await load(job, other)
        let shownFirst = raise(job, item)
        raise(job, 8)
        let foreign = raise(other, 9)
        conflicts.resolve(other, in: second)
        #expect(shown(second) == shownFirst, "What the window shows stays")
        conflicts.answer(shownFirst, with: .skip, applyToAll: false)
        try await engine.nextResolution().reply(.done)
        #expect(shown(second) == foreign)
    }

    @Test("A question that was put aside sets the attention state while no window is open")
    func putAsideWithoutAWindow() async throws {
        prompts.windowOpened(first)
        try await load(job)
        raise(job, item)
        conflicts.putAside(job)
        prompts.windowClosed(first)
        #expect(conflicts.needsAttention)
        prompts.windowOpened(second)
        #expect(!conflicts.needsAttention && shown(second) == nil)
    }

    @Test(
        "A job that is paused or waits for its connection asks nothing until it goes on",
        arguments: [JobState.paused, .waitingForConnection])
    func paused(state: JobState) async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item)
        change(job, state, revision: 1)
        #expect(shown(second) == nil)
        prompts.windowBecameFront(first)
        change(job, .running, revision: 2)
        #expect(shown(second) == question && shown(first) == nil)
    }

    @Test("A prompt does not move to the front window, and moves when its window closes")
    func moving() async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item)
        prompts.windowBecameFront(first)
        change(job, .running, revision: 1)
        #expect(shown(second) == question && shown(first) == nil)
        prompts.windowClosed(second)
        #expect(shown(first) == question)
    }

    @Test("After cancelAll no window gets a prompt, also when windows close one after another")
    func over() async throws {
        openWindows()
        try await load(job)
        let question = raise(job, item)
        prompts.cancelAll()
        raise(job, 10)
        #expect(shown(first) == nil && shown(second) == nil)
        conflicts.answer(question, with: .skip, applyToAll: false)
        conflicts.resolve(job, in: first)
        prompts.windowClosed(second)
        #expect(shown(first) == nil)
        prompts.windowClosed(first)
        raise(job, 11)
        try await engine.settle()
        #expect(shown(first) == nil && shown(second) == nil && !conflicts.needsAttention)
        #expect(engine.resolutions.isEmpty)
    }
}
