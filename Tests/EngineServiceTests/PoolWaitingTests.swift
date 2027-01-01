import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// What a session that could not be opened costs a job (transfers.md section 8). The queue and the pools are real. The
/// queue is made here, because the engine does not tell the attempts of an item.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(3)))
struct Unit_Engine_PoolWaiting {
    /// Each time the connection is back, the job has begun to open its session, and the link is lost before it is there.
    /// An item has five attempts.
    @Test func aConnectionLostBeforeTheSessionExistsUsesNoAttempt() async throws {
        let rounds = 8
        try await withBench { bench in
            var job: JobID?
            for round in 1...rounds {
                let gate = Gate()
                // The first step is for the browse session of the connection.
                bench.server.set { $0.openSteps = [.wait(.opened), .wait(gate)] }
                if round == 1 { try await bench.connect() } else { try await bench.passReconnectionDelay() }
                if job == nil { job = try await bench.queue.submit(bench.download) }
                guard let job else { return }

                try await waitUntil { gate.waiterCount == 1 }
                #expect(bench.server.connects == round)
                #expect(try await bench.queue.unendedItem(of: job)?.item.state == .running, "A run has started")

                bench.server.links[0].lose()
                // Time stands still, so the pool has not connected again when the queue judges the result.
                let item = try await bench.item(of: job, in: .waitingForConnection)
                #expect(item.attempts == 0, "Round \(round)")
                #expect(item.item.lastError == .connectionLost)
                #expect(try await bench.state(of: job) == .waitingForConnection)
            }
            let id = try #require(job)
            bench.server.set { $0.openSteps = [] }
            try await bench.passReconnectionDelay()
            try await waitUntil { try await bench.state(of: id) == .completed }
            #expect(try await bench.local.readAll(.named("far")) == Bench.content)
            #expect(bench.server.opened == rounds + 2, "A browse session for each connection, and one for the transfer")
        }
    }

    /// Nobody would report the connection again, so this must not wait for that.
    @Test func aSessionThatIsRefusedWhileConnectedUsesOneAttempt() async throws {
        try await withBench { bench in
            try await bench.connect()
            bench.server.set { $0.openSteps = [.fail(.connectionLost)] }
            let job = try await bench.queue.submit(bench.download)
            try await bench.expectOneAttempt(of: job)
            // The new browse session, with which the pool has seen that the link is there.
            try await waitUntil { bench.server.opened == 2 }
            #expect(bench.server.connects == 1)
            try await bench.passBackOff(of: job)
            #expect(bench.server.opened == 3)
        }
    }

    /// The link was lost, but the queue hears of the session only when the pool has connected again. Without `late` that
    /// would be a race.
    @Test func aSessionLostBeforeAReconnectionThatIsOverUsesOneAttempt() async throws {
        let late = Gate()
        try await withBench(failuresWaitFor: late) { bench in
            let gate = Gate()
            bench.server.set { $0.openSteps = [.wait(.opened), .wait(gate)] }
            try await bench.connect()
            let job = try await bench.queue.submit(bench.download)
            try await waitUntil { gate.waiterCount == 1 }
            bench.server.links[0].lose()
            try await waitUntil { late.waiterCount == 1 }
            try await bench.passReconnectionDelay()
            try await waitUntil { bench.isConnected }
            late.open()
            try await bench.expectOneAttempt(of: job)
            try await bench.passBackOff(of: job)
            #expect(bench.server.connects == 2)
        }
    }

    private func withBench(
        failuresWaitFor late: Gate? = nil, _ body: (Bench) async throws -> Void
    ) async throws {
        let folder = try #require(EngineFixture.current).folder.appending(path: "journal")
        let bench = try await Bench(journal: folder, failuresWaitFor: late)
        try await withCleanup {
            try await body(bench)
        } cleanup: {
            late?.open()
            // First, so that no run waits for a session.
            await bench.pools.disconnect(bench.spec.id)()
            _ = await bench.queue.endInOrder()
        }
    }
}

/// A transfer queue on the pools, with a fake server and with files that outlive a connection.
private final class Bench: Sendable {
    private final class SessionKey: Sendable {}

    static let content = Data("from afar".utf8)
    private static let backOff = Duration.seconds(1)
    /// Unlike every other time in the pools and the queue.
    private static let delayFactor = 1.1

    let clock = ManualClock()
    let server = FakeServer()
    let local = InMemoryFileSystem(id: .local)
    let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
    let pools: ConnectionPools
    let queue: TransferQueue
    private let app = AppDouble()
    private let key = SessionKey()

    init(journal: URL, failuresWaitFor late: Gate?) async throws {
        let id = FileSystemID.connection(spec.id)
        let remote = InMemoryFileSystem(id: id)
        try await remote.writeFile(.named("far"), Self.content)
        pools = ConnectionPools(
            clock: clock.engineClock, delayFactor: { Self.delayFactor }, localFileSystem: { [local] in local },
            makeLink: { [server] _, pin in
                FileLink(link: try server.makeLink(pin: pin), files: remote, prepare: {})
            })
        pools.begin(session: ObjectIdentifier(key), transport: app, settings: EngineSettings())
        queue = TransferQueue(
            journal: try Journal(directory: journal, engineBuild: "1"),
            sessions: late.map { [pools] in LateFailures(pools: pools, gate: $0) } ?? pools, settings: EngineSettings(),
            clock: clock.engineClock, performer: DataPath(), retry: RetryPolicy(jitter: { 1 }))
        pools.observe(
            statusChanged: { [weak queue] in Task { await queue?.sessionsChanged() } }, jobFileSystems: { [id] })
    }

    /// Copies the file of the server to the local root.
    var download: JobSpec {
        let source = Location(fileSystem: .connection(spec.id), path: .named("far"))
        return JobSpec(
            operation: .copy(
                sources: [SourceRef(location: source)],
                destinationDirectory: Location(fileSystem: .local, path: .root)))
    }

    var isConnected: Bool { pools.status(of: .connection(spec.id)).isConnected }

    func connect() async throws {
        try await pools.connect(spec, certificatePin: nil, prompts: PromptBroker(transport: app))()
    }

    /// Every loss follows a connection, so it is always the first delay.
    func passReconnectionDelay() async throws {
        let delay = Duration.seconds(1) * Self.delayFactor
        try await clock.waitForSleep(delay)
        clock.advance(by: delay)
    }

    func state(of job: JobID) async throws -> JobState? { try await queue.jobs().first { $0.id == job }?.state }

    /// The only item of the job, once it is in `state`.
    func item(of job: JobID, in state: JobItem.State) async throws -> TransferItem {
        try await withDeadline(.seconds(30)) { [queue] in
            while true {
                if let item = try await queue.unendedItem(of: job), item.item.state == state { return item }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func expectOneAttempt(of job: JobID) async throws {
        let item = try await item(of: job, in: .retryWait)
        #expect(item.attempts == 1)
        #expect(item.item.lastError == .connectionLost)
        #expect(isConnected)
    }

    /// The job goes on after its back-off, and succeeds.
    func passBackOff(of job: JobID) async throws {
        try await clock.waitForSleep(Self.backOff)
        #expect(try await queue.unendedItem(of: job)?.item.state == .retryWait)
        clock.advance(by: Self.backOff)
        try await waitUntil { try await self.state(of: job) == .completed }
        #expect(try await local.readAll(.named("far")) == Self.content)
    }
}

/// The pools, but the queue hears of a session that could not be opened only when the gate is open.
private struct LateFailures: SessionProvider {
    let pools: ConnectionPools
    let gate: Gate

    func status(of fileSystem: FileSystemID) -> SessionStatus { pools.status(of: fileSystem) }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        try await pools.browseSession(fileSystem)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        do {
            return try await pools.openTransferSession(fileSystem)
        } catch {
            await gate.waitDeaf()
            throw error
        }
    }
}

extension TransferQueue {
    /// The only item of the job. Nil when the job has ended.
    fileprivate func unendedItem(of job: JobID) throws -> TransferItem? {
        guard unendedJobs.contains(where: { $0.id == job }), let item = try items(of: job, page: 0).items.first
        else { return nil }
        return currentItem(item.id)
    }
}

extension Gate {
    fileprivate static var opened: Gate {
        let gate = Gate()
        gate.open()
        return gate
    }
}

/// As the one of `TestSupport`, for a condition that can throw.
private func waitUntil(_ condition: @escaping @Sendable () async throws -> Bool) async throws {
    try await withDeadline(.seconds(30)) {
        while try await !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }
}
