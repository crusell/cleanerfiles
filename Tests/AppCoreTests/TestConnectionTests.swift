import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TestConnection {
    private let fixture = CoordinatorFixture()
    private let clock = ManualClock()
    private let model: ConnectionTestModel
    private let spec = sftp()
    private var coordinator: PromptCoordinator { fixture.coordinator }
    private var queue: PromptQueue { fixture.queue }
    private var engine: JobEngineDouble { fixture.engine }

    init() {
        model = ConnectionTestModel(coordinator: fixture.coordinator, clock: clock) { [clock] in clock.now.offset }
    }

    // MARK: - Steps

    /// The copies of the connection that `connect` was sent for.
    private var connects: [ConnectionSpec] {
        engine.requests.compactMap { if case .connect(let spec, _) = $0 { spec } else { nil } }
    }

    private var disconnects: [ConnectionID] {
        engine.requests.compactMap { if case .disconnect(let id) = $0 { id } else { nil } }
    }

    /// Starts a test and waits for its `connect`. The engine reports `connecting`.
    private func start(_ spec: ConnectionSpec) async throws -> (spec: ConnectionSpec, call: JobEngineDouble.Call) {
        let count = connects.count
        model.start(spec)
        #expect(model.state == .testing)
        try await until { connects.count == count + 1 }
        let copy = connects[count]
        let call = try await engine.next(.connect(copy, certificatePin: nil))
        fixture.report(copy, .connecting)
        return (copy, call)
    }

    private func stat(_ copy: ConnectionSpec, _ path: VFSPath = .root) -> Request {
        .stat(Location(fileSystem: .connection(copy.id), path: path), followSymlinks: true)
    }

    /// Starts a test and waits for its `stat`.
    private func startAndConnect() async throws -> (spec: ConnectionSpec, call: JobEngineDouble.Call) {
        let (copy, call) = try await start(spec)
        fixture.report(copy, .connected)
        call.reply(.done)
        return (copy, try await engine.next(stat(copy)))
    }

    private func entry(_ kind: Entry.Kind = .directory) -> Reply {
        .entry(Entry(name: name("folder"), kind: kind, isHidden: false, backendSpecific: [:]))
    }

    private func confirm(_ copy: ConnectionSpec) -> Task<HostKeyDecision, Never> {
        let request = HostKeyRequest(
            connection: copy.id, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
            state: .unknown)
        return Task.immediate { [coordinator] in await coordinator.confirmHostKey(request) }
    }

    private func password(_ text: String) -> PromptAnswer { .credential(Secret(bytes: text.utf8), remember: false) }

    /// The test is over, nothing of it is left, and the engine was told to disconnect once.
    private func expectEnd(of copy: ConnectionSpec, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(model.window == nil && model.question == nil, sourceLocation: sourceLocation)
        #expect(queue.openWindows == [fixture.window, fixture.other], sourceLocation: sourceLocation)
        #expect(queue.waiting.isEmpty && !coordinator.needsAttention, sourceLocation: sourceLocation)
        #expect(fixture.connections.states.isEmpty, sourceLocation: sourceLocation)
        try await engine.settle()
        #expect(disconnects == [copy.id], sourceLocation: sourceLocation)
        #expect(clock.sleeperCount == 0, sourceLocation: sourceLocation)
    }

    // MARK: - In the Connections window

    /// Starts a test from the window and waits for its `connect`.
    private func startTest(_ fixture: ConnectionsFixture) async throws -> (ConnectionSpec, JobEngineDouble.Call) {
        let count = fixture.sessionRequests.count
        fixture.model.startTest()
        try await until { fixture.sessionRequests.count > count }
        guard case .connect(let copy, _) = fixture.sessionRequests.last else { throw NotMet() }
        let call = try await fixture.engine.next(.connect(copy, certificatePin: nil))
        fixture.base.report(copy, .connecting)
        return (copy, call)
    }

    private func succeed(_ fixture: ConnectionsFixture) async throws {
        let (copy, call) = try await startTest(fixture)
        fixture.base.report(copy, .connected)
        call.reply(.done)
        try await fixture.engine.next(stat(copy)).reply(entry())
        try await until { fixture.model.test.state != .testing }
    }

    @Test("An edit in the editor cancels a running test and removes a result, and so does another selection")
    func edits() async throws {
        let fixture = try await ConnectionsFixture()
        let saved = try await fixture.save(sftp())
        let editor = try await fixture.select(saved.id)

        _ = try await startTest(fixture)
        editor.type("Renamed", in: .name)
        #expect(fixture.model.test.state == .idle)

        try await succeed(fixture)
        editor.set(.reconnectAutomatically, to: false)
        #expect(fixture.model.test.state == .idle)

        try await succeed(fixture)
        fixture.list.selection = []
        try await until { fixture.model.test.state == .idle }
    }

    @Test("The test takes the typed text, and the first save of a new connection does not cancel it")
    func newConnection() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.model.add(.sftp)
        try await until { fixture.model.editor != nil }
        let editor = try #require(fixture.model.editor)
        editor.type("example.org", in: .host)
        let (copy, _) = try await startTest(fixture)
        #expect(copy.host == "example.org" && copy.id != editor.draft.id)
        try await until { fixture.list.selection == [editor.draft.id] }
        try await fixture.engine.settle()
        #expect(fixture.model.test.state == .testing)
        await fixture.model.close()
        #expect(fixture.model.test.state == .idle)
    }

    @Test("A connection that is not complete, has text that is not valid or has no form is not tested")
    func notTested() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.model.add(.sftp)
        try await until { fixture.model.editor != nil }
        fixture.model.startTest()
        #expect(fixture.model.test.state == .idle)

        let editor = try await fixture.select(try await fixture.save(sftp()).id)
        editor.type("99999", in: .port)
        fixture.model.startTest()
        #expect(fixture.model.test.state == .idle)

        let other = ConnectionSpec(protocol: .ftpsExplicit, host: "ftp.example.org")
        _ = try await fixture.select(try await fixture.save(other).id)
        fixture.model.startTest()
        #expect(fixture.model.test.state == .idle)
        try await fixture.engine.settle()
        #expect(fixture.sessionRequests.isEmpty)
    }

    @Test("A finished test leaves the panes of the main window as they were")
    func noNavigation() async throws {
        let fixture = try await ConnectionsFixture(found: ["/home/site"])
        var spec = sftp()
        spec.localFolder = "~/site"
        spec.initialPath = "/"
        _ = try await fixture.select(try await fixture.save(spec).id)
        let before = fixture.locations
        try await succeed(fixture)
        #expect(fixture.model.test.state == .succeeded(after: fixture.model.test.state.duration))
        #expect(fixture.locations == before && fixture.searched.values.isEmpty)
    }

    // MARK: - The sequence

    @Test("Connect, stat and disconnect, on a connection of its own, with the time of the connect")
    func sequence() async throws {
        let (copy, call) = try await start(spec)
        #expect(copy.id != spec.id && copy == spec.withID(copy.id))
        fixture.report(copy, .connected)
        clock.advance(by: .milliseconds(400))
        call.reply(.done)
        let stat = try await engine.next(stat(copy))
        clock.advance(by: .seconds(1))
        #expect(model.state == .testing && disconnects.isEmpty)
        stat.reply(entry())
        try await until { model.state != .testing }
        #expect(model.state == .succeeded(after: .milliseconds(400)))
        try await expectEnd(of: copy)
        #expect(
            engine.requests == [.connect(copy, certificatePin: nil), self.stat(copy), .disconnect(copy.id)])
        model.cancel()
        #expect(model.state == .idle)
    }

    @Test("The initial folder is looked at, and the root if there is none")
    func initialFolder() async throws {
        for (text, path) in [("/", VFSPath.root), ("/srv//www/", try VFSPath(components: [name("srv"), name("www")]))] {
            var spec = spec
            spec.initialPath = text
            let (copy, call) = try await start(spec)
            call.reply(.done)
            try await engine.next(stat(copy, path)).reply(entry())
            try await until { model.state != .testing }
            #expect(model.state == .succeeded(after: .zero))
        }
    }

    @Test("A connect that fails is the result, without a stat")
    func connectFails() async throws {
        let (copy, call) = try await start(spec)
        call.fail(.connectionRefused)
        try await until { model.state != .testing }
        #expect(model.state == .failed(.connectionRefused))
        try await expectEnd(of: copy)
        #expect(engine.requests == [.connect(copy, certificatePin: nil), .disconnect(copy.id)])
    }

    @Test(
        "What stat says is the result",
        arguments: [
            (Result<Entry.Kind, VFSError>.failure(.permissionDenied(.root)), VFSError.permissionDenied(.root)),
            (.success(.file), .notADirectory(.root)),
        ])
    func statFailures(answer: Result<Entry.Kind, VFSError>, error: VFSError) async throws {
        let (copy, stat) = try await startAndConnect()
        switch answer {
        case .success(let kind): stat.reply(entry(kind))
        case .failure(let error): stat.fail(error)
        }
        try await until { model.state != .testing }
        #expect(model.state == .failed(error))
        try await expectEnd(of: copy)
    }

    @Test("A test that the engine cancels has no result")
    func cancelledByEngine() async throws {
        let (copy, call) = try await start(spec)
        call.fail(.cancelled)
        try await until { model.state != .testing }
        #expect(model.state == .idle)
        try await expectEnd(of: copy)
    }

    @Test("A connection with a field that is not valid is not started")
    func invalid() async throws {
        var spec = spec
        spec.host = "-oProxyCommand=x"
        model.start(spec)
        #expect(model.state == .idle && model.window == nil)
        try await engine.settle()
        #expect(engine.requests.isEmpty)
    }

    // MARK: - Ends

    @Test("Cancel ends the test at once, in connect and in stat", arguments: [false, true])
    func cancel(inStat: Bool) async throws {
        let (copy, call) = inStat ? try await startAndConnect() : try await start(spec)
        model.cancel()
        #expect(model.state == .idle)
        try await expectEnd(of: copy)
        // Late replies.
        fixture.report(copy, .connected)
        call.reply(inStat ? entry() : .done)
        try await expectEnd(of: copy)
        #expect(model.state == .idle && connects.count == 1 && engine.requests.count == (inStat ? 3 : 2))
    }

    @Test("A cancel in the same turn sends nothing and leaves nothing behind")
    func cancelAtOnce() async throws {
        model.start(spec)
        model.cancel()
        try await engine.settle()
        #expect(model.state == .idle && model.window == nil && engine.requests.isEmpty)
        #expect(fixture.connections.states.isEmpty && queue.openWindows == [fixture.window, fixture.other])
        #expect(clock.sleeperCount == 0)
    }

    @Test("The test fails after 30 s, in connect and in stat", arguments: [false, true])
    func limit(inStat: Bool) async throws {
        let (copy, _) = inStat ? try await startAndConnect() : try await start(spec)
        await clock.waitForSleeper()
        #expect(clock.sleeps == [.seconds(30)])
        clock.advance(by: .milliseconds(29_999))
        try await engine.settle()
        #expect(model.state == .testing)
        clock.advance(by: .milliseconds(1))
        try await until { model.state != .testing }
        #expect(model.state == .failed(.timedOut))
        try await expectEnd(of: copy)
    }

    @Test("A second start ends the first test, whose late replies change nothing")
    func secondStart() async throws {
        let (first, firstCall) = try await start(spec)
        let question = fixture.ask(.password, first)
        let (second, secondCall) = try await start(spec)
        #expect(await question.value == .cancelled)
        #expect(first.id != second.id && model.question == nil)
        fixture.report(first, .connected)
        firstCall.reply(.done)
        try await engine.settle()
        #expect(model.state == .testing && disconnects == [first.id])
        #expect(Array(fixture.connections.states.keys) == [second.id])

        secondCall.reply(.done)
        try await engine.next(stat(second)).reply(entry())
        try await until { model.state != .testing }
        #expect(model.state == .succeeded(after: .zero))
        try await engine.settle()
        #expect(disconnects == [first.id, second.id])
        #expect(queue.openWindows == [fixture.window, fixture.other] && fixture.connections.states.isEmpty)
    }

    @Test("A model that goes away ends its test")
    func modelGoes() async throws {
        var model: ConnectionTestModel? = ConnectionTestModel(coordinator: coordinator, clock: clock)
        model?.start(spec)
        try await until { connects.count == 1 }
        let copy = connects[0]
        fixture.report(copy, .connecting)
        let question = fixture.ask(.password, copy)
        #expect(queue.waiting.count == 1)
        model = nil
        #expect(await question.value == .cancelled)
        try await expectEnd(of: copy)
    }

    // MARK: - Questions

    @Test("A question shows in no main window, offers no Remember and does not touch the Keychain")
    func question() async throws {
        try await fixture.keep("stored", for: spec)
        let (copy, call) = try await start(spec)
        let secret = fixture.ask(.password, copy)
        let prompt = try #require(model.question)
        guard case .request(.credential(let question)) = prompt.content else {
            Issue.record("Not a credential question")
            return
        }
        #expect(question.connection == copy && !question.offersRemember && question.note == nil)
        let window = try #require(model.window)
        #expect(queue.prompt(in: window) == prompt && !coordinator.needsAttention)
        #expect(queue.prompt(in: fixture.window) == nil && queue.prompt(in: fixture.other) == nil)
        model.answer(prompt.id, with: password("typed"))
        #expect(await secret.value == .secret("typed"))

        let key = confirm(copy)
        model.answer(try #require(model.question).id, with: .hostKey(.trust))
        #expect(await key.value == .trust)

        fixture.report(copy, .connected)
        call.reply(.done)
        try await engine.next(stat(copy)).reply(entry())
        try await until { model.state != .testing }
        #expect(model.state == .succeeded(after: nil), "The time would be that of the user")
        #expect(try await fixture.settledItems() == ["stored"])
        #expect(fixture.keychain.calls.isEmpty)
        try await expectEnd(of: copy)
    }

    @Test("A question during stat comes to the window of the test too")
    func questionDuringStat() async throws {
        let (copy, stat) = try await startAndConnect()
        let secret = fixture.ask(.password, copy)
        #expect(model.question != nil)
        try await until { queue.background.isEmpty }
        #expect(!coordinator.needsAttention)
        let prompt = try #require(model.question)
        #expect(queue.prompt(in: try #require(model.window)) == prompt)
        model.answer(prompt.id, with: password("typed"))
        #expect(await secret.value == .secret("typed"))
        stat.reply(entry())
        try await until { model.state != .testing }
        #expect(model.state == .succeeded(after: nil))
    }

    @Test("A certificate question of its own connection is one of the test, and stops the limit")
    func certificate() async throws {
        let (copy, call) = try await start(ConnectionSpec(protocol: .ftpsExplicit, host: "example.org"))
        let leaf = CertificateSummary(
            subject: "s", issuer: "i", notBefore: .distantPast, notAfter: .distantFuture,
            sha256: Data(repeating: 1, count: 32))
        func ask() -> Task<CertificateDecision, Never> {
            let request = CertificateRequest(
                connection: copy.id, host: "example.org", port: 21, chain: [leaf], problem: .untrustedIssuer)
            return Task.immediate { [coordinator] in await coordinator.confirmCertificate(request) }
        }
        let decision = ask()
        try await until { model.question != nil && clock.sleeperCount == 0 }
        model.answer(try #require(model.question).id, with: .certificate(.accept))
        #expect(await decision.value == .accept)
        fixture.report(copy, .connected)
        call.reply(.done)
        try await engine.next(stat(copy)).reply(entry())
        try await until { model.state != .testing }
        #expect(model.state == .succeeded(after: nil))
        try await expectEnd(of: copy)
    }

    @Test("A question of another connection is not one of the test, and the test cannot answer it")
    func otherConnection() async throws {
        let other = sftp(host: "other.example.org")
        try await fixture.connect(other)
        let (copy, _) = try await start(spec)
        let secret = fixture.ask(.password, other)
        _ = try await fixture.waitForQuestion()
        let id = try #require(queue.prompt(in: fixture.window)).id
        #expect(model.question == nil)
        model.answer(id, with: .cancel)
        model.cancel()
        #expect(queue.prompt(in: fixture.window)?.id == id && fixture.connections.states[copy.id] == nil)
        secret.cancel()
        _ = await secret.value
    }

    @Test("A file conflict in the window of the test never hides its question")
    func conflict() async throws {
        queue.windowClosed(fixture.window)
        queue.windowClosed(fixture.other)
        let (copy, _) = try await start(spec)
        let window = try #require(model.window)
        #expect(queue.openWindows == [window])
        queue.setConflicts([
            (
                window,
                Conflict(jobID: JobID(), itemID: 1, kind: .fileExists, source: nil, destination: nil, remaining: 0)
            )
        ])
        #expect(queue.prompt(in: window) != nil && model.question == nil)
        let secret = fixture.ask(.password, copy)
        let question = try #require(model.question)
        #expect(queue.prompt(in: window)?.id != question.id)
        model.answer(question.id, with: password("typed"))
        #expect(await secret.value == .secret("typed"))
        #expect(model.question == nil)
        model.cancel()
        #expect(queue.openWindows.isEmpty)
    }

    @Test("The limit stops while a question waits, and begins anew after the answer", arguments: [false, true])
    func limitWithQuestion(inStat: Bool) async throws {
        let (copy, _) = inStat ? try await startAndConnect() : try await start(spec)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(20))
        let first = fixture.ask(.password, copy)
        let second = confirm(copy)
        try await until { clock.sleeperCount == 0 }
        clock.advance(by: .seconds(100))
        try await engine.settle()
        #expect(model.state == .testing)

        model.answer(try #require(model.question).id, with: password("typed"))
        #expect(await first.value == .secret("typed"))
        try await engine.settle()
        #expect(clock.sleeperCount == 0, "Another question waits")
        model.answer(try #require(model.question).id, with: .hostKey(.trust))
        #expect(await second.value == .trust)

        await clock.waitForSleeper()
        #expect(clock.sleeps == [.seconds(30)])
        clock.advance(by: .seconds(29))
        try await engine.settle()
        #expect(model.state == .testing)
        clock.advance(by: .seconds(1))
        try await until { model.state != .testing }
        #expect(model.state == .failed(.timedOut))
        try await expectEnd(of: copy)
    }

    @Test("A question that comes as the limit ends is still asked")
    func questionAtLimit() async throws {
        let (copy, _) = try await start(spec)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(30))
        let secret = fixture.ask(.password, copy)
        try await engine.settle()
        #expect(model.state == .testing && model.question != nil)
        model.cancel()
        #expect(await secret.value == .cancelled)
    }

    @Test("Questions are cancelled with the test, and later ones get cancel without a word", arguments: [false, true])
    func questionsAfterEnd(byLimit: Bool) async throws {
        let (copy, _) = try await start(spec)
        let window = try #require(model.window)
        var wasQuiet: Bool?
        // Called in the middle of the clean-up.
        queue.onWindowsChange = { [queue, fixture] in
            wasQuiet = queue.waiting.isEmpty && fixture.connections.states.isEmpty
        }
        if byLimit {
            await clock.waitForSleeper()
            clock.advance(by: .seconds(30))
            try await until { model.state == .failed(.timedOut) }
        } else {
            let waiting = (fixture.ask(.password, copy), confirm(copy))
            #expect(queue.waiting.count == 2)
            model.cancel()
            #expect(queue.waiting.isEmpty && !coordinator.needsAttention)
            #expect(await waiting.0.value == .cancelled)
            #expect(await waiting.1.value == .cancel)
        }
        #expect(wasQuiet == true && !queue.openWindows.contains(window))

        for _ in 1...2 {
            let late = (fixture.ask(.password, copy), confirm(copy))
            #expect(queue.waiting.isEmpty && queue.background.isEmpty && !coordinator.needsAttention)
            #expect(await late.0.value == .cancelled)
            #expect(await late.1.value == .cancel)
            #expect(!coordinator.needsAttention)
            // And once more after the disconnect.
            try await engine.settle()
        }
        try await expectEnd(of: copy)
    }
}

extension ConnectionTestModel.State {
    /// The window has a real clock.
    fileprivate var duration: Duration? { if case .succeeded(let duration) = self { duration } else { nil } }
}
