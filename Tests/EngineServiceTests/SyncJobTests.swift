import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// A sync plan that becomes a job (transfers.md section 18.6), from the app to two connections with fake servers.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(5)))
struct Unit_Engine_SyncJobs {
    private static let noon = Timestamp(
        seconds: 1_800_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
    private static let unknownPlan = Reply.failure(SyncPlanStore.unknownPlan)

    private let fixture = EngineFixture.current!
    private let left = Remote()
    private let right = Remote()

    // MARK: Helpers

    private static func file(_ name: String, size: UInt64 = 3, modified: Timestamp = noon) -> TreeNode {
        TreeNode(name, .file(size: size, seed: size), modified: modified)
    }

    private static func folder(_ name: String, _ children: [TreeNode]) -> TreeNode {
        TreeNode(name, .directory(children))
    }

    /// Mirror copies, replaces and deletes here. `gone` is a folder that is one entry.
    private func makeTrees() async throws {
        let folder = Self.folder
        let later = Timestamp(
            seconds: Self.noon.seconds + 3_600, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
        try await TreeBuilder.build(
            [
                Self.file("new"), Self.file("changed", size: 5, modified: later),
                folder("sub", [Self.file("same"), folder("deeper", [Self.file("a")])]),
            ], in: .root, on: left.files)
        try await TreeBuilder.build(
            [
                Self.file("changed"), folder("sub", [Self.file("same"), Self.file("extra")]),
                folder("gone", [Self.file("b"), folder("empty", [])]),
            ], in: .root, on: right.files)
    }

    /// That many files on the left side only.
    private func makeFiles(_ names: String...) async throws {
        try await TreeBuilder.build(names.map { Self.file($0) }, in: .root, on: left.files)
    }

    private func makeEngine() -> Engine {
        let engine = fixture.makeEngine()
        engine.backends.register(.sftp) { [left, right] spec, _ in
            try (spec.id == left.spec.id ? left : right).makeLink()
        }
        return engine
    }

    private func sayHello(_ engine: Engine) -> Client {
        // One after another, so that the n-th file is the same in each run.
        var settings = EngineSettings()
        settings.runningItems = 1
        let client = Client(engine)
        client.post(.hello(fixture.hello(settings)))
        return client
    }

    private func connect(_ client: Client) async throws {
        for remote in [left, right] {
            try #require(await client.ask(.connect(remote.spec, certificatePin: nil)) == .done)
        }
    }

    private func start() async throws -> (engine: Engine, client: Client) {
        let engine = makeEngine()
        let client = sayHello(engine)
        try await connect(client)
        return (engine, client)
    }

    private var bothSides: Set<FileSystemID> { [left.files.id, right.files.id] }

    private func compare(_ client: Client, exclude: [String] = []) async throws -> SyncPlan {
        let spec = SyncSpec(
            left: Location(fileSystem: left.files.id, path: .root),
            right: Location(fileSystem: right.files.id, path: .root), mode: .mirror, exclude: exclude)
        let reply = await client.ask(.syncCompare(spec))
        guard case .syncPlan(let plan) = reply else { throw Client.Unexpected(reply: reply) }
        return plan
    }

    private func entries(of plan: SyncPlan, _ client: Client) async throws -> [SyncPlanEntry] {
        let reply = await client.ask(.syncPlanPage(plan.id, page: 0))
        guard case .syncPlanPage(let page) = reply else { throw Client.Unexpected(reply: reply) }
        return page.entries
    }

    private func job(for plan: SyncPlan, _ overrides: [SyncOverride] = []) -> JobSpec {
        JobSpec(operation: .syncExecution(plan: plan.id, overrides: overrides), origin: .sync)
    }

    private func items(of job: JobID, _ client: Client) async throws -> [JobItem] {
        let reply = await client.ask(.jobItems(job, page: 0))
        guard case .jobItems(let page) = reply else { throw Client.Unexpected(reply: reply) }
        return page.items
    }

    private func contents(_ remote: Remote) async throws -> [String: Data?] {
        try await remote.files.contents(below: .root)
    }

    private func expectEqualSides(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        #expect(try await contents(right) == contents(left), sourceLocation: sourceLocation)
    }

    private func expectNothingToDo(_ client: Client, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let counts = try await compare(client).counts
        #expect(counts == SyncPlan.Counts(identical: counts.identical), sourceLocation: sourceLocation)
    }

    private func isStored(_ plan: SyncPlan, in engine: Engine) -> Bool {
        engine.plans.plans.withLock { $0[plan.id] != nil }
    }

    /// The commands after this one wait until the gate is open.
    private func holdLine(of engine: Engine) -> Gate {
        let gate = Gate()
        _ = engine.jobs.enqueue { _ in
            await gate.waitDeaf()
            return .done
        }
        return gate
    }

    private func waitForFileSystems(_ expected: Set<FileSystemID>, of engine: Engine) async throws {
        try await waitUntil { engine.jobs.fileSystemsOfActiveJobs() == expected }
    }

    /// The journal gets nothing more. The next change of a job halts the queue.
    private func refuseWrites(_ engine: Engine) async throws {
        _ = try await engine.jobs.read {
            await $0.refuseWrites()
            return .done
        }
    }

    // MARK: Submit

    @Test func aPlanRunsAsOneJobAndTheNextComparisonFindsNothing() async throws {
        try await makeTrees()
        let (_, client) = try await start()
        let plan = try await compare(client)
        #expect(plan.counts.copy > 0 && plan.counts.update > 0 && plan.counts.delete > 0)

        let id = try await client.submit(job(for: plan))
        let job = try await client.wait(for: id, .completed)

        #expect(job.spec.operation == .syncExecution(plan: plan.id, overrides: []))
        #expect(job.spec.origin == .sync)
        #expect(job.counters.itemsDone == job.counters.itemsTotal)
        #expect(try await client.jobs().map(\.id) == [id])
        #expect(client.conflicts.isEmpty)
        try await expectEqualSides()
        try await expectNothingToDo(client)
    }

    @Test func aPlanThatHasBecomeAJobIsGone() async throws {
        try await makeTrees()
        let (engine, client) = try await start()
        let plan = try await compare(client)
        let id = try await client.submit(job(for: plan))

        #expect(!isStored(plan, in: engine))
        #expect(await client.ask(.syncPlanPage(plan.id, page: 0)) == Self.unknownPlan)
        try await client.wait(for: id, .completed)
        // A second run would take it away.
        try await right.files.writeFile(.named("later"), Data("later".utf8))

        #expect(await client.ask(.submit(job(for: plan))) == Self.unknownPlan)
        #expect(try await client.jobs().map(\.id) == [id])
        #expect(try await right.files.readAll(.named("later")) == Data("later".utf8))
    }

    @Test(arguments: [false, true])
    func aPlanThatIsDiscardedAfterTheSubmitStillRuns(endsSession: Bool) async throws {
        try await makeTrees()
        let (engine, client) = try await start()
        let plan = try await compare(client)
        let line = holdLine(of: engine)

        client.post(.submit(job(for: plan)))
        if endsSession {
            client.session.end()
        } else {
            #expect(await client.ask(.discardSyncPlan(plan.id)) == .done)
        }
        #expect(!isStored(plan, in: engine), "The job is not there yet")
        line.open()

        let other = sayHello(engine)
        try await other.waitForJobs { $0.map(\.state) == [.completed] }
        try await expectEqualSides()
    }

    /// `isDiscarded`: the store does not know the plan any more when the two get their turn.
    @Test(arguments: [false, true])
    func ofTwoSubmitsOfOnePlanOneBecomesAJob(isDiscarded: Bool) async throws {
        try await makeTrees()
        let (engine, client) = try await start()
        let plan = try await compare(client)
        let line = holdLine(of: engine)

        let first = client.post(.submit(job(for: plan)))
        let second = sayHello(engine).post(.submit(job(for: plan)))
        if isDiscarded { client.post(.discardSyncPlan(plan.id)) }
        line.open()

        let id = try Client.jobID(await first.reply)
        #expect(await second.reply == Self.unknownPlan)
        try await client.wait(for: id, .completed)
        #expect(try await client.jobs().map(\.id) == [id])
        try await expectEqualSides()
    }

    @Test func aSubmitThatIsRefusedChangesNothing() async throws {
        try await makeTrees()
        let (engine, client) = try await start()
        let plan = try await compare(client)
        let before = try await contents(right)
        let invalid = Reply.failure(.unsupported(operation: "syncExecution"))
        let override = SyncOverride(entryIndex: 0, action: .skip)

        let missing = SyncOverride(entryIndex: 1_000, action: .skip)
        #expect(await client.ask(.submit(job(for: plan, [missing]))) == invalid)
        #expect(await client.ask(.submit(job(for: plan, [override, override]))) == invalid)
        let unknown = JobSpec(operation: .syncExecution(plan: SyncPlanID(), overrides: []))
        #expect(await client.ask(.submit(unknown)) == Self.unknownPlan)

        #expect(try await client.jobs().isEmpty)
        #expect(try await contents(right) == before)
        #expect(isStored(plan, in: engine))
        // So the user can try again.
        let id = try await client.submit(job(for: plan))
        try await client.wait(for: id, .completed)
        try await expectEqualSides()
    }

    @Test func aPlanStaysWhenTheQueueCannotTakeTheJob() async throws {
        try await makeTrees()
        let (engine, client) = try await start()
        let plan = try await compare(client)
        try await refuseWrites(engine)

        #expect(await client.ask(.submit(job(for: plan))) == .failure(.insufficientSpace))
        #expect(isStored(plan, in: engine))

        // Opens another queue.
        _ = await client.ask(.prepareShutdown)
        client.post(.hello(fixture.hello()))
        try await connect(client)
        let id = try await client.submit(job(for: plan))
        try await client.wait(for: id, .completed)
        try await expectEqualSides()
    }

    // MARK: Items that are skipped

    /// A folder with something that the sync leaves alone must not be deleted, whatever the user has chosen.
    @Test func aRefusedOverrideIsSkippedWithItsReason() async throws {
        try await makeFiles("a")
        try await TreeBuilder.build(
            [Self.folder("old", [Self.file("b"), Self.file("c.keep")])], in: .root, on: right.files)
        let (_, client) = try await start()
        let plan = try await compare(client, exclude: ["*.keep"])
        let old = try #require(try await entries(of: plan, client).first { $0.relativePath.map(\.display) == ["old"] })
        #expect(old.action == .skip)

        let override = SyncOverride(entryIndex: old.index, action: .deleteRight)
        let id = try await client.submit(job(for: plan, [override]))
        let job = try await client.wait(for: id, .completed)

        #expect(job.counters.itemsSkipped == 1)
        let skipped = try await items(of: id, client).filter { $0.state == .skipped }
        #expect(skipped.map(\.warnings) == [["overrideRefused"]])
        #expect(skipped.first?.source?.path == .named("old"))
        // `b` has an entry of its own, which is to be deleted.
        #expect(try await Set(contents(right).keys) == ["a", "old", "old/c.keep"])
    }

    @Test func whatHasChangedSinceTheComparisonIsSkippedAndTheRestIsDone() async throws {
        try await makeFiles("copied", "edited", "taken")
        try await TreeBuilder.build([Self.file("extra"), Self.file("extra edited")], in: .root, on: right.files)
        let (_, client) = try await start()
        let plan = try await compare(client)

        let edit = Data("edited".utf8)
        let options = WriteOptions(mode: .truncate)
        try await left.files.writeFile(.named("edited"), edit, options: options)
        try await right.files.writeFile(.named("taken"), edit, options: options)
        try await right.files.writeFile(.named("extra edited"), edit, options: options)
        let id = try await client.submit(job(for: plan))
        try await client.wait(for: id, .completed)

        let items = try await items(of: id, client)
        let skipped = items.filter { $0.state == .skipped }
        #expect(
            Set(skipped.compactMap { $0.source?.path }) == [.named("edited"), .named("taken"), .named("extra edited")])
        #expect(skipped.allSatisfy { $0.warnings == ["changedSinceComparison"] })
        #expect(items.filter { $0.state == .done }.count == 2)
        let result = try await contents(right)
        #expect(Set(result.keys) == ["copied", "taken", "extra edited"])
        #expect(result["taken"] == edit && result["extra edited"] == edit)
    }

    // MARK: The connections

    @Test func anActiveJobHoldsBothConnections() async throws {
        try await makeFiles("a", "b")
        let (engine, client) = try await start()
        let gate = right.holdWrite(2)
        defer { gate.open() }
        #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty)
        let id = try await client.submit(job(for: compare(client)))
        try await waitUntil { gate.waiterCount == 1 }
        try await waitForFileSystems(bothSides, of: engine)

        #expect(await client.ask(.prepareShutdown) == .done)
        #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty, "The queue is over")

        // Another engine on the same journal. It has no plans and no connections.
        let next = makeEngine()
        let other = sayHello(next)
        try await waitForFileSystems(bothSides, of: next)
        #expect(try await !other.job(id).state.isTerminal)
        gate.open()
        try await connect(other)
        try await other.wait(for: id, .completed)
        try await waitForFileSystems([], of: next)
        try await expectEqualSides()
    }

    /// `reopens`: the job has ended in a queue before this one.
    @Test(arguments: [false, true])
    func retryFailedHoldsBothConnectionsAgain(reopens: Bool) async throws {
        try await makeFiles("a", "b", "c")
        var (engine, client) = try await start()
        right.failWrite(2, with: .permissionDenied(.named("b")))
        let id = try await client.submit(job(for: compare(client)))
        let job = try await client.wait(for: id, .completedWithErrors)
        #expect(job.counters.itemsFailed == 1)
        try await waitForFileSystems([], of: engine)
        if reopens {
            #expect(await client.ask(.prepareShutdown) == .done)
            (engine, client) = try await start()
            _ = try await client.job(id)
            #expect(engine.jobs.fileSystemsOfActiveJobs().isEmpty)
        }

        let gate = right.holdWrite(4)
        defer { gate.open() }
        #expect(await client.ask(.retryFailed(id)) == .done)
        try await waitUntil { gate.waiterCount == 1 }
        try await waitForFileSystems(bothSides, of: engine)
        gate.open()

        try await client.wait(for: id, .completed)
        try await waitForFileSystems([], of: engine)
        try await expectEqualSides()
    }

    // MARK: A crash

    /// The journal gets nothing more while the second file is being copied, and no engine has the plan any more.
    @Test func aJobGoesOnAfterAnEndWithoutOrder() async throws {
        try await makeFiles("a", "b", "c", "d")
        try await TreeBuilder.build([Self.file("x"), Self.file("y")], in: .root, on: right.files)
        let (engine, client) = try await start()
        let gate = right.holdWrite(2)
        defer { gate.open() }
        let id = try await client.submit(job(for: compare(client)))
        try await waitUntil { gate.waiterCount == 1 }
        try await refuseWrites(engine)
        #expect(await client.ask(.pause(id)) == .failure(.insufficientSpace))
        gate.open()
        await engine.jobs.beginShutdown().value
        #expect(try await Set(contents(right).keys).isSuperset(of: ["a", "x", "y"]))
        #expect(try await contents(right)["d"] == nil)

        // While no engine runs.
        let edit = Data("edited".utf8)
        for (remote, name) in [(left, "d"), (right, "y")] {
            try await remote.files.writeFile(.named(name), edit, options: WriteOptions(mode: .truncate))
        }
        let next = makeEngine()
        let other = sayHello(next)
        try await waitForFileSystems(bothSides, of: next)
        try await connect(other)
        try await other.wait(for: id, .completed)

        let result = try await contents(right)
        #expect(Set(result.keys) == ["a", "b", "c", "y"])
        for name in ["a", "b", "c"] { #expect(try await result[name] == left.files.readAll(.named(name))) }
        #expect(result["y"] == edit)
        let skipped = try await items(of: id, other).filter { $0.state == .skipped }
        #expect(Set(skipped.compactMap { $0.source?.path }) == [.named("d"), .named("y")])
        #expect(skipped.allSatisfy { $0.warnings == ["changedSinceComparison"] })
    }
}

extension TransferQueue {
    fileprivate func refuseWrites() {
        journal.beforeWrite = { throw CocoaError(.fileWriteOutOfSpace) }
    }
}

/// One connection: a fake server, and files that outlive its sessions and the engine.
private final class Remote: Sendable {
    let server = FakeServer()
    let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
    let files: InMemoryFileSystem
    /// How many files the jobs have begun to write, and what happens at the next ones, by their number.
    private let writes = Mutex((count: 0, steps: [Int: @Sendable () async throws -> Void]()))

    init() { files = InMemoryFileSystem(id: .connection(spec.id)) }

    /// The first write is 1.
    func holdWrite(_ number: Int) -> Gate {
        let gate = Gate()
        writes.withLock { $0.steps[number] = { try await gate.wait() } }
        return gate
    }

    func failWrite(_ number: Int, with error: VFSError) {
        writes.withLock { $0.steps[number] = { throw error } }
    }

    func makeLink() throws -> any BackendLink {
        FileLink(
            link: try server.makeLink(pin: nil),
            files: FaultyFileSystem(files, faults: [.delay(.openWrite, by: .zero)]) { [self] _ in
                let step = writes.withLock {
                    $0.count += 1
                    return $0.steps[$0.count]
                }
                try await step?()
            }, prepare: {})
    }
}
