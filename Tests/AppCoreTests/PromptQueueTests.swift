import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

extension PromptAnswer {
    fileprivate var hostKey: HostKeyDecision? {
        if case .hostKey(let decision) = self { decision } else { nil }
    }
    fileprivate var isCancel: Bool {
        if case .cancel = self { true } else { false }
    }
    fileprivate var isTimedOut: Bool {
        if case .timedOut = self { true } else { false }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PromptQueue {
    private let clock = ManualClock()
    private let queue: PromptQueue
    private let first = WindowID()
    private let second = WindowID()
    private let job = JobID()

    init() {
        queue = PromptQueue(clock: clock)
        queue.windowOpened(first)
        queue.windowOpened(second)
    }

    private func hostKey(_ fingerprint: String, _ connection: ConnectionID = ConnectionID()) -> PromptRequest {
        .hostKey(
            HostKeyRequest(
                connection: connection, host: "example.org", port: 22, keyType: "ssh-ed25519",
                fingerprint: fingerprint, state: .unknown))
    }

    private func password(_ connection: ConnectionID, prompt: String = "Password:") -> PromptRequest {
        credential(.password, connection, prompt: prompt)
    }

    private func credential(
        _ kind: CredentialKind, _ connection: ConnectionID, prompt: String, note: CredentialQuestion.Note? = nil
    ) -> PromptRequest {
        .credential(
            CredentialQuestion(
                request: CredentialRequest(kind: kind, fileSystem: .connection(connection), prompt: prompt),
                connection: ConnectionSpec(id: connection, protocol: .sftp, host: "example.org"), keyPath: nil,
                offersRemember: false, note: note))
    }

    /// The question is in the queue when this returns.
    private func ask(_ request: PromptRequest, _ origin: PromptOrigin) -> Task<PromptAnswer, Never> {
        Task.immediate { [queue] in await queue.ask(request, origin: origin) }
    }

    private func conflict(_ item: JobItemID, remaining: Int = 0) -> Conflict {
        Conflict(jobID: job, itemID: item, kind: .fileExists, source: nil, destination: nil, remaining: remaining)
    }

    private func shown(_ window: WindowID) -> PromptRequest? {
        if case .request(let request) = queue.prompt(in: window)?.content { request } else { nil }
    }

    private func shownConflict(_ window: WindowID) -> Conflict? {
        if case .conflict(let conflict) = queue.prompt(in: window)?.content { conflict } else { nil }
    }

    /// Answers what the window shows now.
    private func answer(_ window: WindowID, _ decision: HostKeyDecision) throws {
        queue.answer(try #require(queue.prompt(in: window)).id, with: .hostKey(decision))
    }

    /// Lets tasks that are ready to run on the main actor run.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    // MARK: - Order

    @Test("A window shows one prompt at a time, in the order of arrival, and windows do not wait for each other")
    func order() async throws {
        let (a, b, c) = (hostKey("a"), hostKey("b"), hostKey("c"))
        let tasks = [ask(a, .window(first)), ask(b, .window(first)), ask(c, .window(second))]
        #expect(shown(first) == a && shown(second) == c && queue.background.isEmpty)
        try answer(first, .trust)
        #expect(await tasks[0].value.hostKey == .trust)
        #expect(shown(first) == b && shown(second) == c)
        try answer(first, .connectOnce)
        #expect(await tasks[1].value.hostKey == .connectOnce)
        #expect(shown(first) == nil && shown(second) == c)
        try answer(second, .cancel)
        #expect(await tasks[2].value.hostKey == .cancel)
        #expect(clock.sleeperCount == 0, "Nothing in a window has a limit")
    }

    @Test("An answer to a prompt that is gone does nothing")
    func lateAnswer() async throws {
        let (a, b) = (hostKey("a"), hostKey("b"))
        let tasks = [ask(a, .window(first)), ask(b, .window(first))]
        let id = try #require(queue.prompt(in: first)).id
        queue.answer(id, with: .hostKey(.trust))
        queue.answer(id, with: .hostKey(.trust))
        #expect(shown(first) == b)
        try answer(first, .cancel)
        #expect(await tasks[0].value.hostKey == .trust)
        #expect(await tasks[1].value.hostKey == .cancel)
    }

    // MARK: - Identical requests

    @Test("Two identical requests are shown once and both get the answer")
    func identical() async throws {
        let connection = ConnectionID()
        // Neither the server's text nor the note makes it another question.
        let again = credential(.password, connection, prompt: "Again:", note: .rejected)
        let tasks = [ask(password(connection), .window(first)), ask(again, .window(second))]
        #expect(shown(first) == password(connection) && shown(second) == nil)
        let id = try #require(queue.prompt(in: first)).id
        queue.answer(id, with: .credential(Secret(bytes: [1, 2]), remember: true))
        for task in tasks {
            guard case .credential(let secret, remember: true) = await task.value else {
                Issue.record("No secret")
                continue
            }
            #expect(secret.withUnsafeBytes { Array($0) } == [1, 2])
        }
        #expect(shown(first) == nil && shown(second) == nil)
    }

    @Test("Credential requests of another kind or connection are other prompts")
    func otherCredentials() async {
        let connection = ConnectionID()
        let code = credential(.oneTimeCode, connection, prompt: "Password:")
        let requests = [password(connection), code, password(ConnectionID())]
        let tasks = requests.map { ask($0, .background) }
        #expect(queue.background.map(\.content) == requests.map { .request($0) })
        queue.cancelAll()
        for task in tasks { #expect(await task.value.isCancel) }
    }

    @Test("Two keys of one server are two prompts, and an answer counts for its own key only")
    func fingerprints() async throws {
        let connection = ConnectionID()
        let (a, b) = (hostKey("a", connection), hostKey("b", connection))
        let tasks = [ask(a, .window(first)), ask(b, .window(first)), ask(a, .window(first))]
        #expect(shown(first) == a)
        try answer(first, .trust)
        #expect(await tasks[0].value.hostKey == .trust)
        #expect(await tasks[2].value.hostKey == .trust)
        #expect(shown(first) == b)
        try answer(first, .cancel)
        #expect(await tasks[1].value.hostKey == .cancel)
    }

    @Test("A foreground request brings the background prompt that it equals to its window")
    func foregroundJoins() async throws {
        let request = hostKey("a")
        let background = ask(request, .background)
        await clock.waitForSleeper()
        #expect(shown(first) == nil && queue.background.count == 1)
        let foreground = ask(request, .window(first))
        #expect(shown(first) == request && queue.background.isEmpty && clock.sleeperCount == 0)
        try answer(first, .trust)
        #expect(await background.value.hostKey == .trust)
        #expect(await foreground.value.hostKey == .trust)
    }

    // MARK: - The end of the asking task

    @Test("The end of the task in which the engine asked closes its prompt")
    func taskEnds() async throws {
        let (a, b, c) = (hostKey("a"), hostKey("b"), hostKey("c"))
        let tasks = [ask(a, .window(first)), ask(b, .window(first)), ask(c, .window(first))]
        tasks[1].cancel()
        #expect(await tasks[1].value.isCancel)
        #expect(shown(first) == a)
        tasks[0].cancel()
        #expect(await tasks[0].value.isCancel)
        #expect(shown(first) == c)
        tasks[2].cancel()
        #expect(await tasks[2].value.isCancel)
        #expect(shown(first) == nil)
    }

    @Test("The end of a background task ends its limit too")
    func backgroundTaskEnds() async {
        let task = ask(hostKey("a"), .background)
        await clock.waitForSleeper()
        task.cancel()
        #expect(await task.value.isCancel)
        #expect(queue.background.isEmpty && clock.sleeperCount == 0)
    }

    @Test("While one of two askers is left, the prompt stays")
    func oneOfTwoEnds() async throws {
        let request = hostKey("a")
        let tasks = [ask(request, .window(first)), ask(request, .window(first))]
        tasks[0].cancel()
        #expect(await tasks[0].value.isCancel)
        #expect(shown(first) == request)
        try answer(first, .trust)
        #expect(await tasks[1].value.hostKey == .trust)
    }

    @Test("A task that was cancelled before it asks gets cancel and shows nothing")
    func cancelledBefore() async {
        let task = Task { [queue, first] in await queue.ask(hostKey("a"), origin: .window(first)) }
        task.cancel()  // It starts only when this test waits, because both are on the main actor.
        #expect(await task.value.isCancel)
        #expect(queue.prompt(in: first) == nil)
    }

    // MARK: - Background requests

    @Test("A background request ends after 2 minutes, which is not the same as cancel")
    func limit() async {
        let task = ask(hostKey("a"), .background)
        await clock.waitForSleeper()
        #expect(clock.sleeps == [.seconds(120)])
        #expect(queue.prompt(in: first) == nil && queue.prompt(in: second) == nil)
        clock.advance(by: .milliseconds(119_999))
        await settle()
        #expect(queue.background.count == 1)
        clock.advance(by: .milliseconds(1))
        #expect(await task.value.isTimedOut)
        #expect(queue.background.isEmpty)
    }

    @Test("An identical background request does not extend the limit")
    func limitIsShared() async {
        let request = hostKey("a")
        let task = ask(request, .background)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(60))
        let other = ask(request, .background)
        await settle()
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .seconds(60))
        #expect(await task.value.isTimedOut)
        #expect(await other.value.isTimedOut)
    }

    @Test("Review shows the request in that window and ends the limit")
    func review() async throws {
        let request = hostKey("a")
        let task = ask(request, .background)
        await clock.waitForSleeper()
        let id = try #require(queue.background.first).id
        queue.review(id, in: WindowID())
        #expect(queue.background.count == 1, "A window that is not open cannot show it")
        queue.review(id, in: second)
        #expect(shown(second) == request && queue.background.isEmpty && clock.sleeperCount == 0)
        clock.advance(by: .seconds(3600))
        await settle()
        #expect(shown(second) == request)
        try answer(second, .trust)
        #expect(await task.value.hostKey == .trust)
    }

    @Test("Review in the moment in which the limit ends still wins")
    func reviewAtTheLimit() async throws {
        let request = hostKey("a")
        let task = ask(request, .background)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(120))
        queue.review(try #require(queue.background.first).id, in: first)
        await settle()
        #expect(shown(first) == request)
        try answer(first, .trust)
        #expect(await task.value.hostKey == .trust)
    }

    @Test("A closed window makes its requests background ones, with 2 minutes from then")
    func windowCloses() async {
        let (a, b, c) = (hostKey("a"), hostKey("b"), hostKey("c"))
        let tasks = [ask(a, .window(first)), ask(b, .window(first))]
        let other = ask(c, .window(second))
        clock.advance(by: .seconds(600))
        queue.windowClosed(first)
        #expect(queue.prompt(in: first) == nil && shown(second) == c)
        #expect(queue.background.map(\.content) == [.request(a), .request(b)])
        await clock.waitForSleepers(2)
        #expect(clock.sleeps == [.seconds(120), .seconds(120)])
        clock.advance(by: .seconds(120))
        for task in tasks { #expect(await task.value.isTimedOut) }
        #expect(shown(second) == c)
        other.cancel()
        _ = await other.value
    }

    @Test("A request of a window that is not open is a background one")
    func unknownWindow() async {
        let task = ask(hostKey("a"), .window(WindowID()))
        #expect(queue.background.count == 1)
        task.cancel()
        _ = await task.value
    }

    // MARK: - Conflicts

    @Test("Conflicts wait behind requests but keep a sheet that is open")
    func conflictsWait() async throws {
        let (a, b) = (hostKey("a"), hostKey("b"))
        let tasks = [ask(a, .window(first))]
        queue.setConflicts([(first, conflict(1)), (first, conflict(2))])
        #expect(shown(first) == a)
        try answer(first, .trust)
        #expect(shownConflict(first) == conflict(1))
        let later = ask(b, .window(first))
        #expect(shownConflict(first) == conflict(1), "An open sheet stays")
        queue.setConflicts([(first, conflict(2))])
        #expect(shown(first) == b, "The request comes before the second conflict")
        try answer(first, .trust)
        #expect(shownConflict(first) == conflict(2))
        queue.setConflicts([])
        #expect(queue.prompt(in: first) == nil)
        _ = await (tasks[0].value, later.value)
    }

    @Test("A replaced conflict keeps its place, and the window shows the new question")
    func conflictReplaced() throws {
        queue.setConflicts([(first, conflict(1)), (first, conflict(2)), (first, conflict(3))])
        let id = try #require(queue.prompt(in: first)).id
        queue.setConflicts([
            (first, conflict(1, remaining: 5)), (first, conflict(2, remaining: 6)), (first, conflict(3)),
        ])
        #expect(shownConflict(first) == conflict(1, remaining: 5))
        #expect(queue.prompt(in: first)?.id == id && id == .conflict(job, 1))
        queue.setConflicts([(first, conflict(2, remaining: 6)), (first, conflict(3))])
        #expect(shownConflict(first) == conflict(2, remaining: 6))
    }

    @Test("A conflict that goes to another window leaves the first one")
    func conflictMoves() {
        queue.setConflicts([(first, conflict(1)), (second, conflict(2))])
        queue.setConflicts([(second, conflict(1)), (second, conflict(2))])
        #expect(queue.prompt(in: first) == nil)
        #expect(shownConflict(second) == conflict(2), "What a window shows stays")
    }

    @Test("A conflict has no limit and gets no answer from the queue")
    func conflictHasNoLimit() async {
        queue.setConflicts([(first, conflict(1))])
        clock.advance(by: .seconds(1_000_000))
        await settle()
        #expect(shownConflict(first) == conflict(1) && clock.sleeperCount == 0)
        queue.answer(.conflict(job, 1), with: .cancel)
        #expect(shownConflict(first) == conflict(1), "Only ConflictModel takes it away")
        #expect(queue.background.isEmpty)
        queue.windowClosed(first)
        await settle()
        #expect(queue.prompt(in: first) == nil && queue.background.isEmpty && clock.sleeperCount == 0)
    }

    // MARK: - Windows

    @Test("The open windows, the frontmost first, and one call for each change")
    func windows() {
        var changes: [[WindowID]] = []
        queue.onWindowsChange = { [queue] in changes.append(queue.openWindows) }
        #expect(queue.openWindows == [first, second])
        queue.windowBecameFront(second)
        queue.windowBecameFront(second)
        queue.windowOpened(first)
        queue.windowClosed(second)
        queue.windowClosed(second)
        queue.windowBecameFront(second)
        #expect(changes == [[second, first], [first]])
    }

    // MARK: - Quit

    @Test("On quit every outstanding request gets cancel, and so does each later one")
    func quit() async {
        let tasks = [
            ask(hostKey("a"), .window(first)), ask(hostKey("b"), .window(first)), ask(hostKey("c"), .background),
        ]
        await clock.waitForSleeper()
        #expect(!queue.isOver)
        queue.cancelAll()
        #expect(queue.isOver)
        for task in tasks { #expect(await task.value.isCancel) }
        #expect(queue.background.isEmpty && queue.prompt(in: first) == nil && clock.sleeperCount == 0)
        #expect(await queue.ask(hostKey("d"), origin: .window(first)).isCancel)
        #expect(await queue.ask(hostKey("e"), origin: .background).isCancel)
        #expect(queue.background.isEmpty && queue.prompt(in: first) == nil && clock.sleeperCount == 0)
    }

    @Test("After the quit no conflict and no window opens a sheet")
    func nothingAfterQuit() {
        queue.setConflicts([(first, conflict(1)), (second, conflict(2))])
        var changes = 0
        queue.onWindowsChange = { changes += 1 }
        queue.cancelAll()
        #expect(queue.prompt(in: first) == nil && queue.prompt(in: second) == nil)
        let third = WindowID()
        queue.windowOpened(third)
        queue.windowBecameFront(second)
        queue.windowClosed(first)
        queue.setConflicts([(first, conflict(1)), (second, conflict(2)), (third, conflict(3))])
        for window in [first, second, third] { #expect(queue.prompt(in: window) == nil) }
        #expect(changes == 0)
    }

    // MARK: - Secrets

    @Test("The queue does not keep a secret that it delivered")
    func secretIsReleased() async throws {
        let erased = Recorder<Bool>()
        // It drops the answer, because the result of a task would keep the secret.
        let task = Task.immediate { [queue, request = password(ConnectionID()), first] in
            _ = await queue.ask(request, origin: .window(first))
        }
        queue.answer(
            try #require(queue.prompt(in: first)).id,
            with: .credential(Secret(bytes: [1], onErase: { _ in erased.append(true) }), remember: true))
        await task.value
        #expect(erased.values == [true])
    }
}
