import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

// MARK: Fixtures

/// A `hello` makes files, so each test gets a new support folder. It goes after the test, when the queues that the test
/// has opened there are over.
final class EngineFixture: Sendable {
    @TaskLocal static var current: EngineFixture?

    let folder: URL
    /// Not the engines, because a test can check that one is released.
    private let hosts = Mutex<[JobHost]>([])

    fileprivate init() throws {
        let temporary = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        folder = URL(filePath: String(cString: temporary)).appending(path: "cfm-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    var support: String { folder.path(percentEncoded: false) }

    func hello(_ settings: EngineSettings = EngineSettings()) -> Hello {
        Hello(sshAuthSock: nil, supportDirectory: support, cacheDirectory: "\(support)/cache", settings: settings)
    }

    func makeEngine(clock: EngineClock = .system) -> Engine {
        let engine = Engine(clock: clock)
        hosts.withLock { $0.append(engine.jobs) }
        return engine
    }

    fileprivate func remove() async throws {
        for host in hosts.withLock({ $0 }) { await host.beginShutdown().value }
        try FileManager.default.removeItem(at: folder)
    }
}

struct EngineFixtureTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let fixture = try EngineFixture()
        try await withCleanup {
            try await EngineFixture.$current.withValue(fixture) { try await function() }
        } cleanup: {
            try await fixture.remove()
        }
    }
}

extension Trait where Self == EngineFixtureTrait {
    /// `EngineFixture.current` in each test.
    static var engineFixture: Self { EngineFixtureTrait() }
}

/// The local file system with copies that wait until the test opens the gate.
final class CopyGate: Sendable {
    private struct State {
        var isOpen = false
        var entered = 0
    }

    private let ignoresCancel: Bool
    private let state = Mutex(State())

    init(ignoresCancel: Bool = false) {
        self.ignoresCancel = ignoresCancel
    }

    /// How many copies have come to the gate.
    var entered: Int { state.withLock { $0.entered } }

    func open() { state.withLock { $0.isOpen = true } }

    func install(in engine: Engine) throws {
        engine.backends.register(
            FaultyFileSystem(
                try engine.backends.fileSystem(.local), faults: [.delay(.copyWithinFileSystem, by: .zero)]
            ) { [self] _ in
                state.withLock { $0.entered += 1 }
                while !state.withLock({ $0.isOpen }) {
                    if ignoresCancel {
                        await Task { try? await Task.sleep(for: .milliseconds(5)) }.value
                    } else {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            })
    }
}

/// Time that moves only when the test says so. Sleeps are real, but for the one of the timer that removes completed
/// transfers: that ends when the minute has passed here.
private final class TestTime: Sendable {
    private let passed = Mutex(Duration.zero)
    private let start = Date()

    var clock: EngineClock {
        EngineClock(
            now: { [self] in passed.withLock { $0 } },
            sleep: { [self] duration in
                guard duration == .seconds(60) else { return try await Task.sleep(for: duration) }
                let end = passed.withLock { $0 } + duration
                while passed.withLock({ $0 }) < end { try await Task.sleep(for: .milliseconds(5)) }
            },
            date: { [self] in start.addingTimeInterval(passed.withLock { $0 } / .seconds(1)) })
    }

    func advance(by duration: Duration) { passed.withLock { $0 += duration } }
}

/// One app with one session.
struct Client: Sendable {
    /// A request whose reply can be waited for later.
    struct Pending: Sendable {
        let id: RequestID
        private let replies: AsyncStream<Reply>
        private let received: Recorder<Reply>

        fileprivate init(_ request: Request, on session: EngineSession) {
            id = RequestID()
            received = Recorder()
            let (replies, sink) = AsyncStream.makeStream(of: Reply.self)
            self.replies = replies
            session.receive(RequestMessage(id: id, request: request)) { [received] in
                received.append($0)
                sink.yield($0)
                sink.finish()
            }
        }

        var isAnswered: Bool { !received.values.isEmpty }
        /// Ask once.
        var reply: Reply? { get async { await replies.first { _ in true } } }
    }

    let app = AppDouble()
    let session: EngineSession

    init(_ engine: Engine) {
        session = engine.makeSession(transport: app)
    }

    /// Returns when the session has the request.
    @discardableResult
    func post(_ request: Request) -> Pending { Pending(request, on: session) }

    func ask(_ request: Request) async -> Reply? { await post(request).reply }

    func submit(_ spec: JobSpec) async throws -> JobID { try Self.jobID(await ask(.submit(spec))) }

    static func jobID(_ reply: Reply?) throws -> JobID {
        guard case .jobID(let id) = reply else { throw Unexpected(reply: reply) }
        return id
    }

    func jobs() async throws -> [Job] {
        let reply = await ask(.listJobs)
        guard case .jobs(let jobs) = reply else { throw Unexpected(reply: reply) }
        return jobs
    }

    func job(_ id: JobID) async throws -> Job { try #require(try await jobs().first { $0.id == id }) }

    /// Asks again and again until the condition holds.
    func waitForJobs(_ condition: @escaping @Sendable ([Job]) -> Bool) async throws {
        try await withDeadline(.seconds(60)) {
            while try await !condition(jobs()) { try await Task.sleep(for: .milliseconds(10)) }
        }
    }

    /// The job, once it is in one of the states.
    @discardableResult
    func wait(for id: JobID, _ states: JobState...) async throws -> Job {
        try await waitForJobs { jobs in jobs.contains { $0.id == id && states.contains($0.state) } }
        return try await job(id)
    }

    var events: [EngineEvent] {
        app.log.values.compactMap { if case .event(let event) = $0 { event } else { nil } }
    }

    var stateChanges: [JobStateChange] {
        events.compactMap { if case .jobStateChanged(let change) = $0 { change } else { nil } }
    }

    var conflicts: [Conflict] {
        events.compactMap { if case .conflictRaised(let conflict) = $0 { conflict } else { nil } }
    }

    var problems: [QueueProblem] {
        events.compactMap { if case .queueProblem(let problem) = $0 { problem } else { nil } }
    }

    func progressCount(of id: JobID) -> Int {
        events.count { if case .jobProgress(let progress) = $0 { progress.jobID == id } else { false } }
    }

    struct Unexpected: Error { let reply: Reply? }
}

private let notOpen = Reply.failure(
    .other(domain: "EngineService", code: 1, message: "The transfer queue is not open."))
private let unknownJob = Reply.failure(
    .other(domain: "EngineService", code: 2, message: "The job is no longer in the queue."))

extension TransferQueue {
    /// The next change halts the queue.
    fileprivate func refuseWrites() {
        journal.beforeWrite = { throw CocoaError(.fileWriteOutOfSpace) }
    }
}

/// The folders and jobs of a test.
protocol JobFixtures {
    var fixture: EngineFixture { get }
}

extension JobFixtures {
    var files: URL { fixture.folder.appending(path: "files") }

    func location(_ url: URL) throws -> Location {
        let names = url.pathComponents.dropFirst().map { FileName(raw: Data($0.utf8)) }
        return Location(fileSystem: .local, path: try VFSPath(components: names))
    }

    /// `files/<name>` with that many small files, each with its own content.
    func makeTree(_ name: String, count: Int) throws -> URL {
        let folder = files.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for number in 0..<count {
            try Data("\(name) \(number)".utf8).write(to: folder.appending(path: "file \(number)"))
        }
        return folder
    }

    /// Copies into the new folder `files/to-<name>`.
    func copy(_ source: URL, to name: String) throws -> (spec: JobSpec, result: URL) {
        let destination = files.appending(path: "to-\(name)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let spec = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try location(source))], destinationDirectory: try location(destination)))
        return (spec, destination.appending(path: source.lastPathComponent))
    }

    /// The copy of a new small folder.
    func smallCopy(_ name: String) throws -> JobSpec { try copy(makeTree(name, count: 1), to: name).spec }

    func content(of folder: URL) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        return try Dictionary(
            uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: folder.appending(path: $0))) })
    }

    /// From a connection that is not there.
    func copyFromAfar() throws -> JobSpec {
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let source = Location(fileSystem: .connection(ConnectionID()), path: try VFSPath.root.appending("far"))
        return JobSpec(
            operation: .copy(sources: [SourceRef(location: source)], destinationDirectory: try location(files)))
    }

    /// A copy that asks, because its name is taken.
    func conflictingCopy() throws -> (spec: JobSpec, result: URL) {
        let source = files.appending(path: "taken")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source)
        let copy = try copy(source, to: "taken")
        try Data("older".utf8).write(to: copy.result)
        return copy
    }
}

// MARK: The suite

@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(5)))
struct Unit_Engine_Jobs: JobFixtures {
    let fixture = EngineFixture.current!

    private func sayHello(_ engine: Engine, _ settings: EngineSettings = EngineSettings()) -> Client {
        let client = Client(engine)
        client.post(.hello(fixture.hello(settings)))
        return client
    }

    // MARK: Submit

    @Test func aJobThatIsSubmittedRightAfterHelloIsPerformed() async throws {
        let source = try makeTree("tree", count: 30)
        let copy = try copy(source, to: "copy")
        let client = Client(fixture.makeEngine())
        let hello = client.post(.hello(fixture.hello()))
        let submit = client.post(.submit(copy.spec))

        #expect(await hello.reply == .hello(HelloReply(processID: getpid())))
        let id = try Client.jobID(await submit.reply)
        let job = try await client.wait(for: id, .completed)

        #expect(try content(of: copy.result) == content(of: source))
        #expect(job.spec == copy.spec)
        #expect(client.stateChanges.last?.state == .completed)
        #expect(client.stateChanges.last?.counters == job.counters)
        #expect(try await client.jobs().map(\.id) == [id])
        guard case .jobItems(let page) = await client.ask(.jobItems(id, page: 0)) else {
            Issue.record("No items")
            return
        }
        #expect(page.items.count == 31 && !page.hasMore, "The folder and its files")
        #expect(
            await client.ask(.jobItems(id, page: -1)) == .jobItems(JobItemPage(items: [], hasMore: false)))
    }

    @Test func aJobOfAnUnknownConnectionWaits() async throws {
        let client = sayHello(fixture.makeEngine())
        let id = try await client.submit(copyFromAfar())
        try await Task.sleep(for: .milliseconds(300))
        // `waitingForConnection` is for a job that had begun.
        #expect(try await client.job(id).state == .queued)
        #expect(client.stateChanges.isEmpty)
    }

    @Test func anUnknownJobHasItsOwnError() async throws {
        let client = sayHello(fixture.makeEngine())
        let job = JobID()
        for request: Request in [
            .pause(job), .resume(job), .cancel(job), .retryFailed(job), .jobItems(job, page: 0),
            .reorder(job, before: nil),
            .resolveConflict(ConflictResolution(jobID: job, itemID: 1, decision: .skip, applyToAll: false)),
        ] {
            #expect(await client.ask(request) == unknownJob, "\(request)")
        }
        #expect(await client.ask(.removeJobs([job])) == .done)
    }

    // MARK: The order of the commands

    @Test(arguments: [false, true])
    func theLastOfManyCommandsCounts(endsPaused: Bool) async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate()
        try gate.install(in: engine)
        let client = sayHello(engine)
        let id = try await client.submit(smallCopy("a"))
        try await waitUntil { gate.entered > 0 }

        var last: Client.Pending?
        for _ in 0..<200 {
            client.post(endsPaused ? .resume(id) : .pause(id))
            last = client.post(endsPaused ? .pause(id) : .resume(id))
        }
        #expect(await last?.reply == .done)

        #expect(try await (client.job(id).state == .paused) == endsPaused)
        gate.open()
        if endsPaused { #expect(await client.ask(.resume(id)) == .done) }
        try await client.wait(for: id, .completed)
    }

    /// The copy does not stop at once, so the clean-up has not even begun when the job is to be removed.
    @Test func removingRightAfterCancellingRemovesTheJobAndHoldsNothingUp() async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate(ignoresCancel: true)
        try gate.install(in: engine)
        let client = sayHello(engine)
        let other = try await client.submit(copyFromAfar())
        let id = try await client.submit(smallCopy("a"))
        try await waitUntil { gate.entered == 1 }

        let cancel = client.post(.cancel(id))
        let remove = client.post(.removeJobs([id]))
        let pause = client.post(.pause(other))

        #expect(await cancel.reply == .done)
        #expect(await pause.reply == .done, "It does not wait for the clean-up")
        #expect(!remove.isAnswered)
        gate.open()
        #expect(await remove.reply == .done)
        #expect(try await client.jobs().map(\.id) == [other])
    }

    /// Sleeps end only when they are cancelled.
    private var stoppedClock: EngineClock {
        EngineClock(now: { .zero }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, date: { Date() })
    }

    /// A job that was cancelled and is to be removed, while its copy waits at the gate.
    private func removeCancelledJob(_ client: Client, _ gate: CopyGate) async throws -> Client.Pending {
        let id = try await client.submit(smallCopy("a"))
        try await waitUntil { gate.entered == 1 }
        #expect(await client.ask(.cancel(id)) == .done)
        return client.post(.removeJobs([id]))
    }

    @Test func aRemovalIsAnsweredWhenTheCleanUpHasEndedAndNotByTheClock() async throws {
        let engine = fixture.makeEngine(clock: stoppedClock)
        let gate = CopyGate(ignoresCancel: true)
        defer { gate.open() }
        try gate.install(in: engine)
        let client = sayHello(engine)
        let remove = try await removeCancelledJob(client, gate)
        // The answer to this comes after the removal has begun.
        #expect(try await client.jobs().count == 1)
        #expect(!remove.isAnswered)

        gate.open()
        try await waitUntil { remove.isAnswered }
        #expect(await remove.reply == .done)
        #expect(try await client.jobs().isEmpty)
    }

    /// The copy never stops, and still nobody waits for ever.
    @Test func aHaltAnswersARemovalThatWaits() async throws {
        let engine = fixture.makeEngine(clock: stoppedClock)
        let gate = CopyGate(ignoresCancel: true)
        defer { gate.open() }
        try gate.install(in: engine)
        let client = sayHello(engine)
        let other = try await client.submit(copyFromAfar())
        let remove = try await removeCancelledJob(client, gate)
        _ = try await engine.jobs.read {
            await $0.refuseWrites()
            return .done
        }
        #expect(!remove.isAnswered)

        #expect(await client.ask(.pause(other)) == .failure(.insufficientSpace))
        try await waitUntil { remove.isAnswered }
        #expect(await remove.reply == .failure(.insufficientSpace))
    }

    @Test func prepareShutdownAnswersARemovalThatWaits() async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate(ignoresCancel: true)
        defer { gate.open() }
        try gate.install(in: engine)
        let client = sayHello(engine)
        let remove = try await removeCancelledJob(client, gate)

        #expect(await client.ask(.prepareShutdown) == .done)
        try await waitUntil { remove.isAnswered }
        #expect(await remove.reply == notOpen)
    }

    @Test(arguments: [99, 100])
    func theLastOfManyMovesGivesTheOrder(moves: Int) async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate()
        try gate.install(in: engine)
        var settings = EngineSettings()
        settings.runningItems = 1
        let client = sayHello(engine, settings)
        var ids: [JobID] = []
        for name in ["running", "b", "c", "d"] {
            ids.append(try await client.submit(smallCopy(name)))
            if ids.count == 1 { try await waitUntil { gate.entered == 1 } }
        }
        let (b, c, d) = (ids[1], ids[2], ids[3])

        var last: Client.Pending?
        for number in 1...moves {
            last = client.post(number.isMultiple(of: 2) ? .reorder(b, before: d) : .reorder(d, before: b))
        }
        #expect(await last?.reply == .done)

        let expected = moves.isMultiple(of: 2) ? [b, d, c] : [d, b, c]
        #expect(try await client.jobs().map(\.id) == [ids[0]] + expected)
        gate.open()
        for id in ids { try await client.wait(for: id, .completed) }
    }

    /// A queue whose copy does not stop keeps the next one from opening.
    @Test func aRequestThatIsCancelledDuringTheOpeningIsAnsweredAtOnce() async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate(ignoresCancel: true)
        defer { gate.open() }
        try gate.install(in: engine)
        let client = sayHello(engine)
        let first = try await client.submit(smallCopy("first"))
        try await waitUntil { gate.entered == 1 }
        #expect(await client.ask(.prepareShutdown) == .done)

        let next = sayHello(engine)
        let submit = next.post(.submit(try smallCopy("second")))
        let list = next.post(.listJobs)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!submit.isAnswered && !list.isAnswered, "The queue is not open yet")
        let start = ContinuousClock.now
        next.post(.cancelRequest(submit.id))
        next.post(.cancelRequest(list.id))
        #expect(await submit.reply == .failure(.cancelled))
        #expect(await list.reply == .failure(.cancelled))
        #expect(ContinuousClock.now - start < .seconds(1))

        gate.open()
        // The command was in line already, so the job is there.
        try await next.waitForJobs { $0.count == 2 }
        for job in try await next.jobs() { try await next.wait(for: job.id, .completed) }
        #expect(try await next.jobs().first?.id == first)
    }

    // MARK: Events

    @Test func progressIsCoalescedBeforeItIsSent() async throws {
        let time = TestTime()
        let engine = fixture.makeEngine(clock: time.clock)
        let client = sayHello(engine)

        let still = try await client.submit(copy(makeTree("still", count: 2_000), to: "still").spec)
        let job = try await client.wait(for: still, .completed)
        #expect(client.progressCount(of: still) <= 1, "The time stands still")
        expectWholeStory(of: job, in: client)

        // Several jobs, each with the limit for itself.
        var ids: [JobID] = []
        for name in ["one", "two", "three"] {
            ids.append(try await client.submit(copy(makeTree(name, count: 700), to: name).spec))
        }
        var steps = 0
        while try await !client.jobs().allSatisfy(\.state.isTerminal) {
            time.advance(by: .milliseconds(100))
            steps += 1
            try await Task.sleep(for: .milliseconds(30))
        }
        for id in ids {
            let job = try await client.job(id)
            #expect(job.state == .completed)
            #expect(client.progressCount(of: id) <= steps + 1)
            expectWholeStory(of: job, in: client)
        }
        #expect(ids.contains { client.progressCount(of: $0) > 0 })
    }

    /// Every change of the state has come in its order, and nothing after the last one.
    private func expectWholeStory(of job: Job, in client: Client, sourceLocation: SourceLocation = #_sourceLocation) {
        let events = client.events.filter { event in
            switch event {
            case .jobStateChanged(let change): change.jobID == job.id
            case .jobProgress(let progress): progress.jobID == job.id
            default: false
            }
        }
        let changes = client.stateChanges.filter { $0.jobID == job.id }
        var states: [JobState] = []
        for change in changes where change.state != states.last { states.append(change.state) }
        // `queued` comes only if the lister has finished before the first item starts.
        #expect(states.filter { $0 != .queued } == [.running, .completed], sourceLocation: sourceLocation)
        #expect(changes.count { $0.state == .completed } == 1, sourceLocation: sourceLocation)
        #expect(changes.contains { $0.counters.expansionComplete }, sourceLocation: sourceLocation)
        #expect(changes.last?.counters == job.counters, sourceLocation: sourceLocation)
        #expect(events.last == changes.last.map { .jobStateChanged($0) }, sourceLocation: sourceLocation)
    }

    @Test func aSecondSessionGetsTheEventsAndTheOpenQuestions() async throws {
        let engine = fixture.makeEngine()
        let first = sayHello(engine)
        let copy = try conflictingCopy()
        let id = try await first.submit(copy.spec)
        try await waitUntil { first.conflicts.count == 1 }

        let second = sayHello(engine)
        try await waitUntil { second.conflicts.count == 1 }
        first.session.end()
        let before = first.app.log.values.count

        let question = try #require(second.conflicts.first)
        #expect(question.jobID == id && question.kind == .fileExists)
        let answer = ConflictResolution(jobID: id, itemID: question.itemID, decision: .replace, applyToAll: false)
        #expect(await second.ask(.resolveConflict(answer)) == .done)
        try await second.wait(for: id, .completed)
        #expect(try Data(contentsOf: copy.result) == Data("new".utf8))
        #expect(second.stateChanges.last?.state == .completed)
        #expect(first.app.log.values.count == before)
        #expect(await first.ask(.hello(fixture.hello())) == .failure(.cancelled))
        #expect(await first.ask(.pause(id)) == .failure(.cancelled))
    }

    // MARK: The end and the next opening

    @Test func prepareShutdownEndsInOrderAndTheNextEngineGoesOn() async throws {
        let engine = fixture.makeEngine()
        // Slow enough that the job is not done before it is stopped.
        engine.backends.register(
            FaultyFileSystem(
                try engine.backends.fileSystem(.local),
                faults: [.delay(.copyWithinFileSystem, by: .milliseconds(5))]))
        let client = sayHello(engine)
        let source = try makeTree("tree", count: 2_000)
        let copy = try copy(source, to: "copy")
        let id = try await client.submit(copy.spec)
        try await client.waitForJobs { $0[0].counters.itemsDone > 10 }

        let start = ContinuousClock.now
        let both = [client.post(.prepareShutdown), client.post(.prepareShutdown)]
        let late = client.post(.submit(copy.spec))
        for shutdown in both { #expect(await shutdown.reply == .done) }
        // 1 s is the limit for the running items. The rest is for a loaded Mac.
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(await late.reply == notOpen)
        #expect(await client.ask(.submit(copy.spec)) == notOpen)
        #expect(await client.ask(.listJobs) == notOpen)
        #expect(await client.ask(.removeJobs([id])) == notOpen)
        #expect(try endedCleanly() == true)

        var settings = EngineSettings()
        settings.resumesInterruptedTransfers = false
        let next = sayHello(fixture.makeEngine(), settings)
        let restored = try await next.job(id)
        #expect(restored.state == .paused && restored.pauseReason == .restoredPaused)
        #expect(restored.counters.itemsDone < 2_000)
        #expect(await next.ask(.resume(id)) == .done)
        try await next.wait(for: id, .completed)
        #expect(try content(of: copy.result) == content(of: source))
    }

    /// Looks at a copy of the journal, because opening it changes it.
    private func endedCleanly() throws -> Bool? {
        let copy = fixture.folder.appending(path: "journal-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: fixture.folder.appending(path: "Transfers"), to: copy)
        let journal = try Journal(directory: copy, engineBuild: "test")
        defer { journal.close() }
        return journal.previousRun?.endedCleanly
    }

    @Test func helloOpensTheQueueAgainAfterItsEnd() async throws {
        let engine = fixture.makeEngine()
        let client = sayHello(engine)
        let first = try await client.submit(smallCopy("a"))
        try await client.wait(for: first, .completed)

        // None waits for a reply.
        client.post(.prepareShutdown)
        client.post(.hello(fixture.hello()))
        let submit = client.post(.submit(try smallCopy("b")))
        let second = try Client.jobID(await submit.reply)
        try await client.wait(for: second, .completed)
        #expect(try await client.jobs().map(\.id) == [first, second])
    }

    @Test func prepareShutdownWithoutAQueueIsDone() async throws {
        try Data().write(to: fixture.folder.appending(path: "Transfers"))
        let client = sayHello(fixture.makeEngine())
        #expect(await client.ask(.prepareShutdown) == .done)
    }

    @Test func withoutAJournalOnlyTheJobRequestsFail() async throws {
        let blocker = fixture.folder.appending(path: "Transfers")
        try Data().write(to: blocker)
        let client = sayHello(fixture.makeEngine())
        let spec = try smallCopy("a")

        for request: Request in [.submit(spec), .listJobs, .pause(JobID()), .removeJobs([JobID()])] {
            guard case .failure(let error)? = await client.ask(request) else {
                Issue.record("\(request) did not fail")
                continue
            }
            #expect(!"\(error)".contains(fixture.folder.lastPathComponent), "No path")
        }
        guard client.problems.count == 1, case .journalUnavailable = client.problems[0] else {
            Issue.record("Not one problem: \(client.problems)")
            return
        }
        #expect(await client.ask(.list(try location(files), cursor: nil)) == .list(batchCount: 1))
        guard case .entry? = await client.ask(.stat(try location(files), followSymlinks: false)) else {
            Issue.record("No entry")
            return
        }

        try FileManager.default.removeItem(at: blocker)
        client.post(.hello(fixture.hello()))
        try await client.wait(for: client.submit(spec), .completed)
        #expect(client.problems.count == 1)
    }

    @Test func aQueueThatHasHaltedAnswersListJobsUntilHelloOpensAnother() async throws {
        let engine = fixture.makeEngine()
        let client = sayHello(engine)
        let id = try await client.submit(copyFromAfar())
        _ = try await engine.jobs.read {
            await $0.refuseWrites()
            return .done
        }

        #expect(await client.ask(.pause(id)) == .failure(.insufficientSpace))
        #expect(client.problems == [.journalUnavailable(.insufficientSpace)])
        #expect(await client.ask(.cancel(id)) == .failure(.insufficientSpace))
        #expect(try await client.jobs().map(\.id) == [id])
        #expect(client.problems.count == 1)

        client.post(.hello(fixture.hello()))
        #expect(await client.ask(.pause(id)) == .done)
        #expect(try await client.job(id).state == .paused)
    }

    // MARK: Settings

    @Test func theLaterOfTwoSettingsCounts() async throws {
        let engine = fixture.makeEngine()
        let gate = CopyGate()
        try gate.install(in: engine)
        var settings = EngineSettings()
        settings.runningItems = 1
        let client = sayHello(engine, settings)
        for count in [4, 2] {
            settings.runningItems = count
            client.post(.updateSettings(settings))
        }
        var ids: [JobID] = []
        for number in 0..<5 { ids.append(try await client.submit(smallCopy("\(number)"))) }

        try await waitUntil { gate.entered >= 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(gate.entered == 2)
        gate.open()
        for id in ids { try await client.wait(for: id, .completed) }
    }

    /// One that is done, and one whose source is not there.
    private func submitBoth(_ client: Client) async throws -> (completed: JobID, failed: JobID) {
        let completed = try await client.submit(smallCopy("\(UUID())"))
        let missing = files.appending(path: "missing")
        let failed = try await client.submit(copy(missing, to: "missing").spec)
        try await client.wait(for: completed, .completed)
        try await client.wait(for: failed, .failed)
        return (completed, failed)
    }

    @Test func onlyAQuitRemovesCompletedTransfersOnQuit() async throws {
        var settings = EngineSettings()
        settings.completedTransfers = .removeOnQuit
        let engine = fixture.makeEngine()
        let client = sayHello(engine, settings)
        let (completed, failed) = try await submitBoth(client)

        // As when the engine exits because the app has gone.
        await engine.jobs.beginShutdown().value
        client.post(.hello(fixture.hello(settings)))
        #expect(try await client.jobs().map(\.id) == [completed, failed])

        #expect(await client.ask(.prepareShutdown) == .done)
        client.post(.hello(fixture.hello(settings)))
        #expect(try await client.jobs().map(\.id) == [failed])
    }

    @Test func completedTransfersGoAfterOneHour() async throws {
        let time = TestTime()
        let engine = fixture.makeEngine(clock: time.clock)
        let client = sayHello(engine)
        let (first, failed) = try await submitBoth(client)
        time.advance(by: .seconds(3_700))
        #expect(try await client.jobs().count == 2, "The setting is to keep them")

        // At the change of the setting.
        var settings = EngineSettings()
        settings.completedTransfers = .removeAfterOneHour
        #expect(await client.ask(.updateSettings(settings)) == .done)
        try await client.waitForJobs { jobs in !jobs.contains { $0.id == first } }
        #expect(try await client.jobs().map(\.id) == [failed])

        // By the timer.
        let second = try await client.submit(smallCopy("second"))
        try await client.wait(for: second, .completed)
        time.advance(by: .seconds(3_000))
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await client.jobs().map(\.id) == [failed, second])
        time.advance(by: .seconds(660))
        try await client.waitForJobs { $0.map(\.id) == [failed] }

        // At the opening.
        let third = try await client.submit(smallCopy("third"))
        try await client.wait(for: third, .completed)
        #expect(await client.ask(.prepareShutdown) == .done)
        time.advance(by: .seconds(3_700))
        client.post(.hello(fixture.hello(settings)))
        try await client.waitForJobs { $0.map(\.id) == [failed] }
    }

    // MARK: measureTree

    @Test func measureTreeSendsProgressAndThenTheTotal() async throws {
        let client = sayHello(fixture.makeEngine())
        let folder = try makeTree("tree", count: 500)
        let bytes = try content(of: folder).values.reduce(0) { $0 + UInt64($1.count) }

        let request = client.post(.measureTree(try location(folder)))
        #expect(
            await request.reply
                == .treeSize(TreeSize(bytes: bytes, items: 500, unreadableDirectories: 0)))
        let progress = client.events.compactMap {
            if case .measureTreeProgress(let progress) = $0 { progress } else { nil }
        }
        #expect(!progress.isEmpty && progress.allSatisfy { $0.requestID == request.id })
    }

    @Test func measureTreeStopsWhenItIsCancelled() async throws {
        let engine = fixture.makeEngine()
        let far = InMemoryFileSystem(id: .connection(ConnectionID()))
        for number in 0..<200 { try await far.createDirectory(VFSPath.root.appending("folder \(number)")) }
        engine.backends.register(FaultyFileSystem(far, faults: [.delay(.list, by: .milliseconds(200))]))
        let client = sayHello(engine)

        let request = client.post(.measureTree(Location(fileSystem: far.id, path: .root)))
        try await waitUntil { !client.events.isEmpty }
        let start = ContinuousClock.now
        client.post(.cancelRequest(request.id))
        #expect(await request.reply == .failure(.cancelled))
        #expect(ContinuousClock.now - start < .seconds(1))
    }
}

// MARK: The exit

/// `IdleExit` with a real queue. No session of XPC is needed for that.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(5)))
struct Unit_Engine_JobsAtExit: JobFixtures {
    private static let grace = Duration.milliseconds(100)

    let fixture = EngineFixture.current!
    private let engine: Engine
    private let gate = CopyGate(ignoresCancel: true)
    private let exits = Recorder<Bool>()

    init() throws {
        engine = fixture.makeEngine()
        try gate.install(in: engine)
    }

    /// As `SessionOwner` makes it. `mayEnd` holds the shutdown up, once it has begun.
    private func makeIdleExit(
        shutdowns: Recorder<Bool> = Recorder(), mayEnd: @escaping @Sendable () -> Bool = { true }
    ) -> IdleExit {
        IdleExit(
            grace: Self.grace, isWorking: { [jobs = engine.jobs] in await jobs.isWorking() },
            beginShutdown: { [jobs = engine.jobs] in
                let shutdown = jobs.beginShutdown()
                shutdowns.append(true)
                return Task {
                    await shutdown.value
                    while !mayEnd() { try? await Task.sleep(for: .milliseconds(5)) }
                }
            }, onIdle: { [exits] in exits.append(true) })
    }

    private func open(_ idleExit: IdleExit) -> Client {
        idleExit.sessionOpened()
        let client = Client(engine)
        client.post(.hello(fixture.hello()))
        return client
    }

    private func close(_ client: Client, _ idleExit: IdleExit) {
        client.session.end()
        idleExit.sessionClosed()
    }

    @Test func aRunningJobKeepsTheEngine() async throws {
        let idleExit = makeIdleExit()
        let client = open(idleExit)
        let copy = try copy(makeTree("a", count: 1), to: "a")
        // The app is gone before its job has begun.
        client.post(.submit(copy.spec))
        close(client, idleExit)
        try await waitUntil { [gate] in gate.entered == 1 }
        try await Task.sleep(for: Self.grace * 10)
        #expect(exits.values.isEmpty)

        gate.open()
        try await waitUntil { [exits] in exits.values.count == 1 }
        #expect(try content(of: copy.result).count == 1, "The job was done first")
    }

    @Test func jobsThatWaitForSomebodyDoNotKeepTheEngine() async throws {
        gate.open()
        let idleExit = makeIdleExit()
        let client = open(idleExit)
        let paused = try await client.submit(copyFromAfar())
        #expect(await client.ask(.pause(paused)) == .done)
        _ = try await client.submit(copyFromAfar())
        _ = try await client.submit(conflictingCopy().spec)
        try await waitUntil { client.conflicts.count == 1 }

        close(client, idleExit)
        try await waitUntil { [exits] in exits.values.count == 1 }
    }

    @Test func aSessionBeforeTheShutdownFindsTheQueueUntouched() async throws {
        let shutdowns = Recorder<Bool>()
        let idleExit = makeIdleExit(shutdowns: shutdowns)
        let first = open(idleExit)
        let id = try await first.submit(smallCopy("a"))
        try await waitUntil { [gate] in gate.entered == 1 }
        close(first, idleExit)
        try await Task.sleep(for: Self.grace * 3)

        let second = open(idleExit)
        gate.open()
        try await second.wait(for: id, .completed)
        try await Task.sleep(for: Self.grace * 5)
        #expect(shutdowns.values.isEmpty && exits.values.isEmpty)
        #expect(gate.entered == 1, "The copy was not begun again")
        close(second, idleExit)
        try await waitUntil { [exits] in exits.values.count == 1 }
    }

    @Test func aSessionAfterTheShutdownHasBegunGetsAnotherQueue() async throws {
        gate.open()
        let shutdowns = Recorder<Bool>()
        let mayEnd = Switch()
        let idleExit = makeIdleExit(shutdowns: shutdowns, mayEnd: { mayEnd.isOn })
        let first = open(idleExit)
        let done = try await first.submit(smallCopy("a"))
        try await first.wait(for: done, .completed)
        close(first, idleExit)
        try await waitUntil { shutdowns.values.count == 1 }

        let second = open(idleExit)
        let submit = second.post(.submit(try smallCopy("b")))
        mayEnd.turnOn()
        let id = try Client.jobID(await submit.reply)
        try await second.wait(for: id, .completed)
        #expect(try await second.jobs().map(\.id) == [done, id])
        try await Task.sleep(for: Self.grace * 5)
        #expect(exits.values.isEmpty)

        close(second, idleExit)
        try await waitUntil { [exits] in exits.values.count == 1 }
        #expect(shutdowns.values.count == 2)
    }

    /// The queue has halted, and a copy of it still runs.
    @Test func theEngineStaysUntilNothingCanWriteAnyMore() async throws {
        let shutdowns = Recorder<Bool>()
        let idleExit = makeIdleExit(shutdowns: shutdowns)
        let client = open(idleExit)
        let id = try await client.submit(smallCopy("a"))
        try await waitUntil { [gate] in gate.entered == 1 }
        _ = try await engine.jobs.read {
            await $0.refuseWrites()
            return .done
        }
        #expect(await client.ask(.pause(id)) == .failure(.insufficientSpace))

        close(client, idleExit)
        try await waitUntil { shutdowns.values.count == 1 }
        try await Task.sleep(for: Self.grace * 5)
        #expect(exits.values.isEmpty)
        gate.open()
        try await waitUntil { [exits] in exits.values.count == 1 }
    }
}

/// Turned on by a test while closures read it.
final class Switch: Sendable {
    private let storage = Atomic(false)

    var isOn: Bool { storage.load(ordering: .acquiring) }
    func turnOn() { storage.store(true, ordering: .releasing) }
}
