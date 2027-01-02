import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import SSHTransport

/// The pools as the app and the transfer queue use them, with a fake server.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(2)))
struct Unit_Engine_PoolRouting: JobFixtures {
    private static let idleTime = Duration.seconds(5)
    private static let content = Data("from afar".utf8)

    let fixture = EngineFixture.current!
    private let clock = ManualClock()
    private let server = FakeServer()
    private let reads = ReadGate()
    private let engine: Engine
    private let spec = ConnectionSpec(protocol: .sftp, host: "example.org")

    init() {
        engine = fixture.makeEngine(clock: clock.engineClock)
        engine.backends.register(.sftp) { [server, reads] spec, context in
            let files = InMemoryFileSystem(id: .connection(spec.id))
            return FileLink(
                link: try server.makeLink(pin: context.certificatePin),
                files: FaultyFileSystem(files, faults: [.delay(.read, by: .zero)]) { _ in try await reads.pass() },
                prepare: {
                    let sink = try await files.openWrite(.named("far"), options: WriteOptions(mode: .truncate))
                    try await sink.write(Self.content)
                    try await sink.finish()
                })
        }
    }

    // MARK: Helpers

    private func sayHello(runningItems: Int = 4) -> Client {
        var settings = EngineSettings()
        settings.runningItems = runningItems
        settings.idleDisconnectSeconds = Int(Self.idleTime.components.seconds)
        let client = Client(engine)
        client.post(.hello(fixture.hello(settings)))
        return client
    }

    private func connect(_ client: Client) async throws {
        try #require(await client.ask(.connect(spec, certificatePin: nil)) == .done)
    }

    private var root: Location { Location(fileSystem: .connection(spec.id), path: .root) }

    /// Copies the file of the server to `files/to-<name>`.
    private func download(_ name: String) throws -> (spec: JobSpec, result: URL) {
        let copy = try copy(files.appending(path: "far"), to: name)
        guard case .copy(_, let destination) = copy.spec.operation else { return copy }
        let source = Location(fileSystem: .connection(spec.id), path: .named("far"))
        return (
            JobSpec(operation: .copy(sources: [SourceRef(location: source)], destinationDirectory: destination)),
            copy.result
        )
    }

    /// Lets time go by until the connection is disconnected as idle.
    private func waitForIdleDisconnect(_ client: Client) async throws {
        try await waitUntil { [clock, spec] in
            clock.advance(by: .seconds(1))
            return client.states(spec.id).last == .disconnected(.idle)
        }
    }

    /// Time goes on, because an attempt that failed just before its connection came back is repeated after a delay.
    private func waitForEnd(of job: JobID, _ client: Client) async throws {
        try await withDeadline(.seconds(60)) { [clock] in
            while try await client.job(job).state != .completed {
                clock.advance(by: .milliseconds(100))
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Lets more than the idle time go by.
    private func expectNoIdleDisconnect(
        _ client: Client, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<12 {
            clock.advance(by: .seconds(1))
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(client.states(spec.id) == [.connecting, .connected], sourceLocation: sourceLocation)
    }

    /// The engine knows that a job names the connection.
    private func waitForActiveJob() async throws {
        try await waitUntil { [engine, spec] in engine.jobs.fileSystemsOfActiveJobs().contains(.connection(spec.id)) }
    }

    // MARK: Connect

    @Test func connectSendsTheStatesBeforeItsReply() async throws {
        let client = sayHello()
        let states = Recorder<[ConnectionState]>()
        let replies = Recorder<Reply>()
        let request = RequestMessage(id: RequestID(), request: .connect(spec, certificatePin: Data([7])))
        client.session.receive(request) { [spec] in
            states.append(client.states(spec.id))
            replies.append($0)
        }
        try await waitUntil { !replies.values.isEmpty }
        #expect(replies.values == [.done])
        #expect(states.values == [[.connecting, .connected]])
        #expect(server.state.withLock { $0.pins } == [Data([7])])
    }

    @Test func aListingWorksThroughThePool() async throws {
        let client = sayHello()
        #expect(await client.ask(.list(root, cursor: nil)) == .failure(.connectionLost))
        try await connect(client)
        #expect(await client.ask(.list(root, cursor: nil)) == .list(batchCount: 1))
        let names = client.events.compactMap {
            if case .listingBatch(let batch) = $0 { batch.entries.map(\.name.display) } else { nil }
        }
        #expect(names == [["far"]])
        #expect(server.opened == 1, "It uses the browse session")
    }

    @Test(arguments: [ConnectionProtocol.smb, .scp])
    func aProtocolWithoutAFactoryIsUnsupported(_ kind: ConnectionProtocol) async throws {
        let client = sayHello()
        let spec = ConnectionSpec(protocol: kind, host: "example.org")
        #expect(
            await client.ask(.connect(spec, certificatePin: nil)) == .failure(.unsupported(operation: "connect")))
        #expect(client.app.log.values.isEmpty)
    }

    @Test(arguments: [false, true])
    func aLinkGetsWhatSSHNeeds(hasRuntimeDirectory: Bool) async throws {
        let engine = Engine(runtimeDirectory: hasRuntimeDirectory ? "/private/tmp/not-used" : nil)
        let settings = Recorder<SSHTransportSettings?>()
        engine.backends.register(.sftp) { [server] _, context in
            settings.append(context.ssh)
            return try server.makeLink(pin: nil)
        }
        var hello = fixture.hello()
        hello.sshAuthSock = "/agent/of/the/app"
        engine.store(hello)
        try await engine.pools.connect(spec, certificatePin: nil, prompts: PromptBroker(transport: AppDouble()))()

        #expect(settings.values.count == 1)
        let ssh = try #require(settings.values.first)
        #expect((ssh != nil) == hasRuntimeDirectory)
        guard let ssh else { return }
        #expect(ssh.runtimeDirectory == "/private/tmp/not-used")
        #expect(ssh.knownHosts === engine.knownHosts)
        #expect(ssh.authSocket == "/agent/of/the/app")
        #expect(ssh.userName == NSUserName())
        #expect(ssh.homeDirectory.hasPrefix("/"))
        #expect(ssh.askpassPath.hasPrefix("/") && ssh.askpassPath.hasSuffix("/Helpers/cfm-askpass"))
    }

    #if DEBUG
        @Test func theTimeLimitOfTheDebugConnectionEndsItsQuestion() async throws {
            let client = sayHello()
            let spec = DebugConnection.spec(.init(prompts: [.credential], promptTimeoutMilliseconds: 50))
            let error = VFSError.authenticationFailed(reason: "The question was not answered in time.")
            #expect(await client.ask(.connect(spec, certificatePin: nil)) == .failure(error))
            let question = await client.app.nextQuestion()
            #expect(await client.app.nextCancelled() == question.id)
            #expect(client.states(spec.id) == [.connecting, .disconnected(.failed(error))])
        }
    #endif

    // MARK: Jobs

    @Test func aJobWaitsForItsConnectionAndGoesOnAfterALoss() async throws {
        let client = sayHello()
        let copy = try download("a")
        let id = try await client.submit(copy.spec)
        try await waitForActiveJob()
        #expect(try await client.job(id).state == .queued)
        #expect(server.links.isEmpty, "A job does not connect what the app has never connected")

        reads.hold()
        defer { reads.open() }
        try await connect(client)
        try await waitUntil { [reads, clock] in
            clock.advance(by: .milliseconds(100))
            return reads.waiting > 0
        }
        #expect(try await client.job(id).state == .running)

        server.links[0].lose()
        try await waitUntil { [spec] in client.states(spec.id).last == .reconnecting(attempt: 1) }
        reads.fail(.connectionLost)
        try await client.wait(for: id, .waitingForConnection)

        reads.open()
        try await waitUntil { [clock] in clock.sleeps.contains { $0 >= .seconds(0.8) && $0 <= .seconds(1.2) } }
        clock.advance(by: .seconds(1.2))
        try await waitForEnd(of: id, client)
        #expect(try Data(contentsOf: copy.result) == Self.content)
        #expect(client.states(spec.id) == [.connecting, .connected, .reconnecting(attempt: 1), .connected])
    }

    /// Its connection must still be there when it gets a slot.
    @Test func aJobWithoutASlotKeepsItsConnection() async throws {
        let gate = CopyGate()
        try gate.install(in: engine)
        defer { gate.open() }
        let client = sayHello(runningItems: 1)
        try await connect(client)
        let local = try await client.submit(smallCopy("local"))
        try await waitUntil { gate.entered == 1 }
        let copy = try download("a")
        let id = try await client.submit(copy.spec)
        try await waitForActiveJob()

        try await expectNoIdleDisconnect(client)
        #expect(server.opened == 1, "The job has no session")
        gate.open()
        try await client.wait(for: local, .completed)
        try await waitForEnd(of: id, client)
        #expect(try Data(contentsOf: copy.result) == Self.content)

        try await waitForIdleDisconnect(client)
        #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty)
        #expect(server.openSessions.isEmpty)
    }

    @Test func aJobThatAsksKeepsItsConnection() async throws {
        let client = sayHello()
        try await connect(client)
        let copy = try download("a")
        try Data("older".utf8).write(to: copy.result)
        let id = try await client.submit(copy.spec)
        try await waitUntil { client.conflicts.count == 1 }
        try await waitForActiveJob()

        try await expectNoIdleDisconnect(client)
        let answer = ConflictResolution(
            jobID: id, itemID: client.conflicts[0].itemID, decision: .replace, applyToAll: false)
        #expect(await client.ask(.resolveConflict(answer)) == .done)
        try await waitForEnd(of: id, client)
        #expect(try Data(contentsOf: copy.result) == Self.content)
        try await waitForIdleDisconnect(client)
    }

    @Test func aPausedJobDoesNotKeepItsConnectionAndConnectsItWhenItGoesOn() async throws {
        let gate = CopyGate()
        try gate.install(in: engine)
        defer { gate.open() }
        let client = sayHello(runningItems: 1)
        try await connect(client)
        _ = try await client.submit(smallCopy("local"))
        try await waitUntil { gate.entered == 1 }
        let id = try await client.submit(download("a").spec)
        try await waitForActiveJob()
        #expect(await client.ask(.pause(id)) == .done)
        #expect(!engine.jobs.fileSystemsOfActiveJobs().contains(root.fileSystem))
        try await waitForIdleDisconnect(client)

        #expect(await client.ask(.resume(id)) == .done)
        try await waitUntil { [spec] in
            client.states(spec.id) == [.connecting, .connected, .disconnected(.idle), .connecting, .connected]
        }
        gate.open()
        try await waitForEnd(of: id, client)
    }

    @Test func aNewJobConnectsWhatWasDisconnectedAsIdle() async throws {
        let client = sayHello()
        try await connect(client)
        try await waitForIdleDisconnect(client)
        let copy = try download("a")
        let id = try await client.submit(copy.spec)
        try await waitForEnd(of: id, client)
        #expect(try Data(contentsOf: copy.result) == Self.content)
        #expect(server.links.count == 2)
    }

    @Test func aRequestConnectsWhatWasDisconnectedAsIdle() async throws {
        let client = sayHello()
        try await connect(client)
        try await waitForIdleDisconnect(client)
        #expect(await client.ask(.list(root, cursor: nil)) == .list(batchCount: 1))
    }

    @Test func aRestoredJobIsKnown() async throws {
        let client = sayHello()
        let id = try await client.submit(download("a").spec)
        #expect(await client.ask(.prepareShutdown) == .done)
        #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty, "The queue is over")
        client.post(.hello(fixture.hello()))
        try await waitForActiveJob()
        #expect(try await client.job(id).state == .queued)
        #expect(await client.ask(.cancel(id)) == .done)
        #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty)
    }

    // MARK: Jobs that wait for their connection

    /// How a job has come to wait for its connection.
    enum Wait: CaseIterable {
        /// It has not started yet.
        case fromTheStart
        /// The connection was lost before its session was there.
        case withoutASession
        /// The connection was lost in the middle of the file.
        case withPartialData
    }

    private struct WaitingJob {
        let client: Client
        let id: JobID
        /// Its destination.
        let folder: URL
        /// A job that has not started stays `queued`.
        let state: JobState
    }

    /// Time stands still. The pool waits for the delay before its first reconnection.
    private func waitingJob(_ wait: Wait, replacing older: Data? = nil) async throws -> WaitingJob {
        let client = sayHello()
        try await connect(client)
        var copy = try download("a")
        let folder = copy.result.deletingLastPathComponent()
        if let older {
            try older.write(to: copy.result)
            copy.spec.conflictPolicy = .overwrite
        }
        let id: JobID
        switch wait {
        case .fromTheStart:
            try await loseConnection(client)
            id = try await client.submit(copy.spec)
            try await waitForActiveJob()
        case .withoutASession:
            let gate = Gate()
            server.set { $0.openSteps = [.wait(gate)] }
            id = try await client.submit(copy.spec)
            try await waitUntil { gate.waiterCount == 1 }
            try await loseConnection(client)
        case .withPartialData:
            reads.hold(after: 1)
            id = try await client.submit(copy.spec)
            try await waitUntil { [reads] in reads.waiting > 0 }
            try await loseConnection(client)
            reads.fail(.connectionLost)
        }
        let state = wait == .fromTheStart ? JobState.queued : .waitingForConnection
        try await client.wait(for: id, state)
        reads.open()
        let names = try content(of: folder).keys.filter { $0 != "far" }
        #expect(names.count == (wait == .withPartialData ? 1 : 0), "The partial file")
        #expect(try content(of: folder)["far"] == older)
        return WaitingJob(client: client, id: id, folder: folder, state: state)
    }

    private func loseConnection(_ client: Client) async throws {
        server.links[0].lose()
        try await waitUntil { [spec] in client.states(spec.id).last == .reconnecting(attempt: 1) }
    }

    /// After the clean-up of the cancelled job, and still when nothing of the queue runs any more.
    private func expectContent(_ expected: [String: Data], of job: WaitingJob) async throws {
        try await waitUntil { (try? content(of: job.folder)) == expected }
        #expect(try await reply(to: .prepareShutdown, job.client) == .done)
        #expect(try content(of: job.folder) == expected)
    }

    /// No timer can have helped.
    private func expectThatTimeStoodStill(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(clock.now == ManualClock().now, sourceLocation: sourceLocation)
        #expect(server.connects == 1, sourceLocation: sourceLocation)
    }

    @Test(arguments: Wait.allCases)
    func aWaitingJobIsPausedAtOnce(_ wait: Wait) async throws {
        let job = try await waitingJob(wait)
        #expect(try await reply(to: .pause(job.id), job.client) == .done)
        #expect(try await job.client.job(job.id).state == .paused)
        expectThatTimeStoodStill()
    }

    @Test(arguments: Wait.allCases)
    func aWaitingJobIsCancelledAtOnceAndLeavesNothing(_ wait: Wait) async throws {
        let job = try await waitingJob(wait)
        #expect(try await reply(to: .cancel(job.id), job.client) == .done)
        #expect(try await job.client.job(job.id).state == .cancelled)
        try await expectContent([:], of: job)
        expectThatTimeStoodStill()
    }

    @Test(arguments: Wait.allCases)
    func aWaitingJobDoesNotHoldUpTheShutdown(_ wait: Wait) async throws {
        let job = try await waitingJob(wait)
        #expect(try await reply(to: .prepareShutdown, job.client) == .done)
        #expect(server.links.map(\.isClosed) == [true])
        try await withDeadline(.seconds(60)) { [engine] in await engine.beginShutdown().value }
        #expect(try content(of: job.folder)["far"] == nil)
        expectThatTimeStoodStill()
    }

    @Test(arguments: Wait.allCases)
    func theCancelOfAWaitingJobKeepsTheFileThatItWouldReplace(_ wait: Wait) async throws {
        let older = Data("older".utf8)
        let job = try await waitingJob(wait, replacing: older)
        #expect(try await reply(to: .cancel(job.id), job.client) == .done)
        #expect(try await job.client.job(job.id).state == .cancelled)
        try await expectContent(["far": older], of: job)
        expectThatTimeStoodStill()
    }

    /// The connection stays away, because the pool has given up or because the app has disconnected.
    @Test(arguments: Wait.allCases, [true, false])
    func aWaitingJobDoesNothing(_ wait: Wait, hasGivenUp: Bool) async throws {
        let job = try await waitingJob(wait)
        if hasGivenUp {
            server.set { $0.connectSteps = Array(repeating: .fail(.connectionRefused), count: 6) }
            try await waitUntil { [clock, spec] in
                clock.advance(by: .seconds(1))
                return job.client.states(spec.id).last == .disconnected(.failed(.connectionRefused))
            }
        } else {
            #expect(try await reply(to: .disconnect(spec.id), job.client) == .done)
        }
        // A step that nobody takes: `opened` has only the sessions that were opened in the end.
        server.set { $0.openSteps = [.wait(Gate())] }
        let opened = server.opened
        let changes = job.client.stateChanges.count

        for _ in 0..<120 {
            clock.advance(by: .seconds(30))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.connects == (hasGivenUp ? 7 : 1), "The pool alone has connected")
        #expect(server.links.count == 1)
        #expect(server.opened == opened)
        #expect(server.state.withLock { $0.openSteps.count } == 1)
        #expect(job.client.stateChanges.count == changes)
        #expect(try await job.client.job(job.id).state == job.state)
        guard case .jobItems(let page) = try await reply(to: .jobItems(job.id, page: 0), job.client) else {
            Issue.record("No items")
            return
        }
        #expect(page.items.allSatisfy { $0.state == .pending || $0.state == .waitingForConnection })
    }

    private func reply(to request: Request, _ client: Client) async throws -> Reply? {
        try await withDeadline(.seconds(60)) { await client.ask(request) }
    }

    // MARK: Terminals

    @Test func aTerminalGetsItsArgumentsOnlyFromAConnectedLink() async throws {
        let client = sayHello()
        #expect(await client.ask(.openTerminalInfo(spec.id)) == .failure(.connectionLost))
        try await connect(client)
        #expect(
            await client.ask(.openTerminalInfo(spec.id)) == .terminalInfo(TerminalInfo(arguments: ["ssh", "link"])))
        #expect(server.connects == 1)
        #expect(await client.ask(.disconnect(spec.id)) == .done)
        #expect(await client.ask(.openTerminalInfo(spec.id)) == .failure(.connectionLost))
        #expect(server.connects == 1, "It does not connect")
    }

    @Test func aBackendWithoutAShellHasNoTerminal() async throws {
        engine.backends.register(.ftp) { [server] _, _ in try server.makeLink(pin: nil) }
        let ftp = ConnectionSpec(protocol: .ftp, host: "example.org")
        let client = sayHello()
        try #require(await client.ask(.connect(ftp, certificatePin: nil)) == .done)
        #expect(
            await client.ask(.openTerminalInfo(ftp.id)) == .failure(.unsupported(operation: "openTerminalInfo")))
    }

    @Test(arguments: [false, true])
    func aTerminalKeepsItsConnection(endsWithTheSession: Bool) async throws {
        let client = sayHello()
        try await connect(client)
        let other = sayHello()
        #expect(await other.ask(.terminalOpened(spec.id)) == .done)
        try await expectNoIdleDisconnect(client)
        if endsWithTheSession {
            other.session.end()
            #expect(await other.ask(.terminalOpened(spec.id)) == .failure(.cancelled))
        } else {
            #expect(await other.ask(.terminalClosed(spec.id)) == .done)
        }
        try await waitForIdleDisconnect(client)
    }

    // MARK: The end

    /// The end that a test asks for, and what must be closed when its reply comes.
    enum End: CaseIterable { case disconnect, prepareShutdown }

    private func expectClosed(_ end: End, _ situation: String, _ client: Client) async {
        let start = ContinuousClock.now
        let reply = await client.ask(end == .disconnect ? .disconnect(spec.id) : .prepareShutdown)
        let time = ContinuousClock.now - start
        #expect(reply == .done)
        #expect(server.openSessions.isEmpty)
        #expect(server.links.map(\.isClosed) == [true])
        #expect(time < .seconds(1))
        print("Closed after \(end) \(situation): \(time)")
        #expect(client.states(spec.id).last == .disconnected(.requested))
    }

    @Test(arguments: End.allCases)
    func theEndClosesEverySession(_ end: End) async throws {
        let client = sayHello()
        try await connect(client)
        var sessions: [TransferSession] = []
        for _ in 0..<4 { sessions.append(try await engine.pools.openTransferSession(root.fileSystem)) }
        #expect(server.openSessions.count == 5)
        await expectClosed(end, "with five sessions", client)
        #expect(await client.ask(.list(root, cursor: nil)) == .failure(.connectionLost))
    }

    @Test(arguments: End.allCases)
    func theEndEndsAConnect(_ end: End) async throws {
        let gate = Gate()
        server.set { $0.connectSteps = [.wait(gate)] }
        let client = sayHello()
        let connect = client.post(.connect(spec, certificatePin: nil))
        try await waitUntil { gate.waiterCount == 1 }
        await expectClosed(end, "during a connect", client)
        #expect(await connect.reply == .failure(.cancelled))
    }

    @Test(arguments: End.allCases)
    func theEndMakesAnOpenQuestionVoid(_ end: End) async throws {
        server.set { $0.connectSteps = [.askForPassword] }
        let client = sayHello()
        let connect = client.post(.connect(spec, certificatePin: nil))
        let question = await client.app.nextQuestion()
        await expectClosed(end, "with an open prompt", client)
        #expect(await connect.reply == .failure(.cancelled))
        #expect(await client.app.nextCancelled() == question.id)
    }

    @Test func afterPrepareShutdownOnlyHelloAllowsConnections() async throws {
        let client = sayHello()
        try await connect(client)
        let shutdown = client.post(.prepareShutdown)
        let late = client.post(.connect(spec, certificatePin: nil))
        #expect(await shutdown.reply == .done)
        #expect(await late.reply == .failure(.cancelled))
        #expect(await client.ask(.connect(spec, certificatePin: nil)) == .failure(.cancelled))

        client.post(.hello(fixture.hello()))
        try await connect(client)
        #expect(await client.ask(.list(root, cursor: nil)) == .list(batchCount: 1))
    }

    @Test func aRunningJobIsPausedBeforeItsSessionIsClosed() async throws {
        let client = sayHello()
        try await connect(client)
        reads.hold()
        defer { reads.open() }
        let id = try await client.submit(download("a").spec)
        try await waitUntil { [reads] in reads.waiting > 0 }
        let shutdown = client.post(.prepareShutdown)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!shutdown.isAnswered)
        #expect(server.openSessions.count == 2, "The run still has its session")
        reads.open()
        #expect(await shutdown.reply == .done)
        #expect(server.openSessions.isEmpty)
        client.post(.hello(fixture.hello()))
        try await connect(client)
        try await waitForEnd(of: id, client)
    }

    /// As `SessionOwner` ends the engine.
    @Test func theExitClosesTheConnectionsAndALaterSessionIsServed() async throws {
        let first = sayHello()
        try await connect(first)
        first.session.end()
        let shutdown = engine.beginShutdown()
        let second = sayHello()
        try await connect(second)
        await shutdown.value
        #expect(await second.ask(.list(root, cursor: nil)) == .list(batchCount: 1))
        #expect(server.links.map(\.isClosed) == [true, false])

        second.session.end()
        await engine.beginShutdown().value
        #expect(server.links.map(\.isClosed) == [true, true])
        #expect(server.openSessions.isEmpty)
    }

    @Test func theEndOfASessionEndsItsConnects() async throws {
        server.set { $0.connectSteps = [.askForPassword] }
        let client = sayHello()
        let connect = client.post(.connect(spec, certificatePin: nil))
        _ = await client.app.nextQuestion()
        client.session.end()
        #expect(await connect.reply == .failure(.cancelled))
        try await waitUntil { [server] in server.links.allSatisfy(\.isClosed) }
    }

    @Test func nothingKeepsTheEngine() async throws {
        weak var engine: Engine?
        weak var pools: ConnectionPools?
        weak var jobs: JobHost?
        do {
            let new = Engine()
            (engine, pools, jobs) = (new, new.pools, new.jobs)
            new.backends.register(.sftp) { [server] _, _ in try server.makeLink(pin: nil) }
            let client = Client(new)
            client.post(.hello(fixture.hello()))
            try await connect(client)
            client.session.end()
            await new.beginShutdown().value
        }
        while engine != nil || pools != nil || jobs != nil { try await Task.sleep(for: .milliseconds(5)) }
    }
}

extension Client {
    /// Of one connection, in their order.
    fileprivate func states(_ id: ConnectionID) -> [ConnectionState] {
        events.compactMap {
            if case .connectionStateChanged(let change) = $0, change.connection == id { change.state } else { nil }
        }
    }
}

/// Holds the reads of the files, or lets them fail.
private final class ReadGate: Sendable {
    private struct State {
        var isHeld = false
        /// How many reads may still pass while it is held.
        var allowed = 0
        var error: VFSError?
        var waiting = 0
    }

    private let state = Mutex(State())

    var waiting: Int { state.withLock { $0.waiting } }

    /// From the read after the next `count` on.
    func hold(after count: Int = 0) {
        state.withLock {
            $0.isHeld = true
            $0.allowed = count
        }
    }
    func fail(_ error: VFSError) { state.withLock { $0.error = error } }
    func open() { state.withLock { $0 = State() } }

    func pass() async throws {
        while true {
            let isOpen = try state.withLock { state in
                if let error = state.error { throw error }
                if state.isHeld, state.allowed > 0 {
                    state.allowed -= 1
                    return true
                }
                state.waiting += state.isHeld ? 1 : 0
                return !state.isHeld
            }
            if isOpen { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
