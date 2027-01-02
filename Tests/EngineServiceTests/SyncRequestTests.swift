import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import EngineService

/// The requests of a sync plan (transfers.md section 18.3), from the app to two connections with fake servers.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(2)))
struct Unit_Engine_SyncRequests {
    private static let noon = Timestamp(
        seconds: 1_800_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

    private let fixture = EngineFixture.current!
    private let clock = ManualClock()
    private let engine: Engine
    /// Its listings have only minutes, as those of FTP.
    private let left = Remote(precision: .minute)
    private let right = Remote()

    init() {
        engine = fixture.makeEngine(clock: clock.engineClock)
        engine.backends.register(.sftp) { [left, right] spec, _ in
            try (spec.id == left.spec.id ? left : right).makeLink()
        }
    }

    // MARK: Helpers

    private static func file(_ name: String, modified: Timestamp = noon) -> TreeNode {
        TreeNode(name, .file(size: 3, seed: 1), modified: modified)
    }

    private static func folder(_ name: String, _ children: [TreeNode]) -> TreeNode {
        TreeNode(name, .directory(children))
    }

    /// Three levels on both sides, so that each side is listed three times. The left side has two files more.
    private func makeTrees() async throws {
        let (file, folder) = ({ Self.file($0) }, Self.folder)
        try await TreeBuilder.build(
            [file("a"), folder("sub", [file("b"), folder("deeper", [file("c")])])], in: .root, on: left.files)
        try await TreeBuilder.build([file("a"), folder("sub", [folder("deeper", [])])], in: .root, on: right.files)
    }

    private static let rows = [
        Row("a", .skip), Row("sub", .skip), Row("sub/b", .copyToRight), Row("sub/deeper", .skip),
        Row("sub/deeper/c", .copyToRight),
    ]

    private struct Row: Equatable {
        var path: String
        var action: SyncPlanEntry.Action

        init(_ path: String, _ action: SyncPlanEntry.Action) {
            self.path = path
            self.action = action
        }
    }

    private func connect(_ change: (inout EngineSettings) -> Void = { _ in }) async throws -> Client {
        var settings = EngineSettings()
        change(&settings)
        let client = Client(engine)
        client.post(.hello(fixture.hello(settings)))
        for remote in [left, right] {
            try #require(await client.ask(.connect(remote.spec, certificatePin: nil)) == .done)
        }
        return client
    }

    private var spec: SyncSpec {
        SyncSpec(
            left: Location(fileSystem: left.files.id, path: .root),
            right: Location(fileSystem: right.files.id, path: .root))
    }

    private func plan(_ comparison: Client.Pending) async throws -> SyncPlan {
        let reply = await comparison.reply
        guard case .syncPlan(let plan) = reply else { throw Client.Unexpected(reply: reply) }
        return plan
    }

    private func page(_ page: Int, of plan: SyncPlanID, _ client: Client) async throws -> SyncPlanPage {
        let reply = await client.ask(.syncPlanPage(plan, page: page))
        guard case .syncPlanPage(let page) = reply else { throw Client.Unexpected(reply: reply) }
        return page
    }

    private func rows(of plan: SyncPlanID, _ client: Client) async throws -> [Row] {
        try await page(0, of: plan, client).entries.map {
            Row($0.relativePath.map(\.display).joined(separator: "/"), $0.action)
        }
    }

    private var storedPlans: Set<SyncPlanID> { Set(engine.plans.plans.withLock { $0.keys }) }

    /// Lets time go by until the connection is in that state.
    private func passTime(until state: ConnectionState, _ remote: Remote, _ client: Client) async throws {
        try await waitUntil { [clock] in
            if client.states(remote.spec.id).last == state { return true }
            clock.advance(by: .seconds(1))
            return false
        }
    }

    /// The left one. Returns when its sessions are closed, so that what runs in them fails.
    private func loseLink(_ client: Client) async throws {
        left.server.links[0].lose()
        try await waitUntil { [left] in
            client.states(left.spec.id).last == .reconnecting(attempt: 1) && left.server.openSessions.isEmpty
        }
    }

    /// Time for something that must not happen.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    // MARK: The comparison

    @Test func aComparisonSendsProgressAndThenThePlan() async throws {
        try await makeTrees()
        let client = try await connect()

        let comparison = client.post(.syncCompare(spec))
        let plan = try await plan(comparison)

        let progress = SyncCompareProgress(requestID: comparison.id, itemsCompared: 0, currentPath: .root)
        #expect(client.progress == [progress])
        #expect(plan.spec == spec)
        #expect(plan.createdAt == clock.engineClock.date())
        #expect(!plan.reconnectedDuringCompare)
        #expect(plan.counts == SyncPlan.Counts(copy: 2, identical: 3, bytesToCopy: 6))
        #expect(try await rows(of: plan.id, client) == Self.rows)
        #expect(storedPlans == [plan.id])
    }

    /// Each listing of the left side takes 100 ms, and every folder has one item.
    @Test func progressComesAtOnceAndThenAtMostEvery250Milliseconds() async throws {
        for remote in [left, right] {
            var node = Self.folder("10", [])
            for level in (1..<10).reversed() { node = Self.folder("\(level)", [node]) }
            try await TreeBuilder.build([node], in: .root, on: remote.files)
        }
        left.beforeCall.withLock {
            $0 = { [clock] call in if call.isListing { clock.advance(by: .milliseconds(100)) } }
        }
        let client = try await connect()

        _ = try await plan(client.post(.syncCompare(spec)))

        #expect(client.progress.map(\.itemsCompared) == [0, 3, 6, 9])
        #expect(client.progress.map(\.currentPath.components.count) == [0, 3, 6, 9])
    }

    @Test func aComparisonThatFailsLeavesNoPlan() async throws {
        let client = try await connect()
        var spec = spec
        spec.right = Location(fileSystem: right.files.id, path: .named("missing"))
        #expect(await client.ask(.syncCompare(spec)) == .failure(.notFound(.named("missing"))))
        spec.right = Location(fileSystem: .connection(ConnectionID()), path: .root)
        #expect(await client.ask(.syncCompare(spec)) == .failure(.connectionLost))
        #expect(storedPlans.isEmpty)
    }

    @Test func aCancelledComparisonLeavesNoPlan() async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }

        #expect(await client.ask(.cancelRequest(comparison.id)) == .done)
        #expect(await comparison.reply == .failure(.cancelled))

        gate.open()
        try await settle()
        #expect(storedPlans.isEmpty)
        #expect(left.listings == 2)
    }

    /// The last operation of the comparison is done already, so that nothing in the comparison itself stops it.
    @Test(arguments: [false, true])
    func anEndThatComesWithTheResultLeavesNoPlan(ofSession: Bool) async throws {
        // Its time is not exact in the listing, so that it is asked for.
        let modified = Timestamp(
            seconds: Self.noon.seconds + 30, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
        for remote in [left, right] {
            try await TreeBuilder.build([Self.file("a", modified: modified)], in: .root, on: remote.files)
        }
        let client = try await connect()
        let gate = left.hold(.stat(2), isDeaf: true)
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }

        if ofSession { client.session.end() } else { client.post(.cancelRequest(comparison.id)) }
        gate.open()

        #expect(await comparison.reply == .failure(.cancelled))
        #expect(storedPlans.isEmpty)
    }

    /// The app has cancelled before it got the reply, so it never learns which plan it would have to discard.
    @Test func aCancelThatComesAfterTheReplyFreesThePlan() async throws {
        try await makeTrees()
        let client = try await connect()
        let other = Client(engine)
        other.post(.hello(fixture.hello()))
        let comparison = client.post(.syncCompare(spec))
        let plan = try await plan(comparison)
        let kept = try await self.plan(client.post(.syncCompare(spec)))

        #expect(await other.ask(.cancelRequest(comparison.id)) == .done)
        #expect(storedPlans == [plan.id, kept.id], "It is not its request")
        #expect(await client.ask(.cancelRequest(comparison.id)) == .done)
        #expect(storedPlans == [kept.id])
    }

    // MARK: Pages

    @Test func thePagesGiveEachEntryOnceAndInOrder() async throws {
        try await TreeBuilder.build((0..<2_000).map { Self.file("\($0)") }, in: .root, on: left.files)
        let client = try await connect()
        let plan = try await plan(client.post(.syncCompare(spec)))

        var pages: [SyncPlanPage] = []
        for number in 0..<4 { pages.append(try await page(number, of: plan.id, client)) }

        #expect(pages.map(\.entries.count) == [500, 500, 500, 500])
        #expect(pages.map(\.hasMore) == [true, true, true, false])
        #expect(pages.flatMap(\.entries).map(\.index) == Array(0..<2_000))
        #expect(Set(pages.flatMap(\.entries).map(\.relativePath)).count == 2_000)
    }

    @Test func thePageAfterTheLastEntryIsEmpty() async throws {
        let client = try await connect()
        let plans = engine.plans
        let entry = SyncPlanEntry(
            index: 0, relativePath: [], kind: .file, left: nil, right: nil, difference: .identical, action: .skip,
            isConflict: false)
        for (count, sizes) in [(0, [0, 0]), (1, [1, 0]), (500, [500, 0]), (501, [500, 1, 0])] {
            let plan = SyncPlan(
                id: SyncPlanID(), spec: spec, createdAt: Date(), reconnectedDuringCompare: false, counts: .init())
            let entries = Array(repeating: entry, count: count)
            plans.add(
                SyncPlanStore.Stored(plan: plan, entries: entries), request: RequestID(),
                session: ObjectIdentifier(client.session))
            for (number, size) in sizes.enumerated() {
                let page = try await page(number, of: plan.id, client)
                #expect(page.entries.count == size)
                #expect(page.hasMore == (number < sizes.count - 2), "Page \(number) of \(count) entries")
            }
        }
    }

    @Test(arguments: [-1, .min, 1, .max, Int.max / SyncPlanStore.pageSize, Int.max / SyncPlanStore.pageSize + 1])
    func aPageThatDoesNotExistIsEmpty(number: Int) async throws {
        try await makeTrees()
        let client = try await connect()
        let plan = try await plan(client.post(.syncCompare(spec)))
        #expect(try await page(number, of: plan.id, client) == SyncPlanPage(entries: [], hasMore: false))
    }

    // MARK: The end of a plan

    @Test func aDiscardedPlanIsGone() async throws {
        try await makeTrees()
        let client = try await connect()
        let plan = try await plan(client.post(.syncCompare(spec)))
        let other = try await self.plan(client.post(.syncCompare(spec)))

        // The page is asked for before the answer.
        let discarding = client.post(.discardSyncPlan(plan.id))
        #expect(await client.ask(.syncPlanPage(plan.id, page: 0)) == .failure(SyncPlanStore.unknownPlan))
        #expect(await discarding.reply == .done)

        #expect(await client.ask(.discardSyncPlan(plan.id)) == .done, "It is not there any more")
        #expect(storedPlans == [other.id])
    }

    @Test func theEndOfASessionFreesItsPlansAndNotThoseOfAnother() async throws {
        try await makeTrees()
        let client = try await connect()
        let other = Client(engine)
        other.post(.hello(fixture.hello()))
        _ = try await plan(client.post(.syncCompare(spec)))
        _ = try await plan(client.post(.syncCompare(spec)))
        let kept = try await plan(other.post(.syncCompare(spec)))

        client.session.end()

        #expect(storedPlans == [kept.id])
        #expect(try await rows(of: kept.id, other) == Self.rows)
    }

    @Test func theEndOfASessionStopsItsComparison() async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(3))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }

        client.session.end()
        #expect(await comparison.reply == .failure(.cancelled))

        gate.open()
        try await settle()
        #expect(storedPlans.isEmpty)
    }

    // MARK: A lost connection

    /// The comparison waits while the pool connects again, and goes on with the folder it was on.
    @Test func aLostLinkIsWaitedFor() async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }

        try await loseLink(client)
        gate.open()
        try await settle()
        #expect(!comparison.isAnswered)
        #expect(await client.ask(.list(spec.left, cursor: nil)) == .failure(.connectionLost), "No other request waits")

        try await passTime(until: .connected, left, client)
        let plan = try await plan(comparison)
        #expect(plan.reconnectedDuringCompare)
        #expect(try await rows(of: plan.id, client) == Self.rows)
        #expect(left.listings == 4, "Only the folder it was on is listed again")
        #expect(client.states(right.spec.id) == [.connecting, .connected])
    }

    /// The session fails first, and the pool begins to open another. The comparison waits for that one already when the
    /// pool hears that the link is lost.
    @Test func aLinkWhoseLossIsNoticedWithTheNextSessionIsWaitedFor() async throws {
        try await makeTrees()
        let client = try await connect()
        let opening = Gate()
        left.server.set {
            $0.openSteps = [.wait(opening)]
            $0.connectSteps = [.fail(.connectionRefused)]
        }
        left.beforeCall.withLock { $0 = { if $0 == .list(2) { throw VFSError.connectionLost } } }
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { opening.waiterCount == 1 }
        try await settle()
        try await loseLink(client)
        try await settle()
        #expect(!comparison.isAnswered)

        try await passTime(until: .connected, left, client)
        let plan = try await plan(comparison)
        #expect(plan.reconnectedDuringCompare)
        #expect(try await rows(of: plan.id, client) == Self.rows)
        #expect(
            client.states(left.spec.id) == [
                .connecting, .connected, .reconnecting(attempt: 1), .reconnecting(attempt: 2), .connected,
            ])
    }

    /// The same when the comparison waits already while a manual attempt fails.
    @Test func aFailedManualConnectDoesNotEndTheWait() async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }
        try await loseLink(client)
        gate.open()
        try await settle()

        left.server.set { $0.connectSteps = [.fail(.connectionRefused)] }
        #expect(await client.ask(.connect(left.spec, certificatePin: nil)) == .failure(.connectionRefused))
        try await settle()
        #expect(!comparison.isAnswered)

        try await passTime(until: .connected, left, client)
        #expect(try await plan(comparison).reconnectedDuringCompare)
    }

    @Test func aReconnectionThatIsGivenUpEndsTheComparison() async throws {
        try await makeTrees()
        let client = try await connect { $0.reconnectAttempts = 2 }
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }
        left.server.set { $0.connectSteps = [.fail(.timedOut), .fail(.connectionRefused)] }
        try await loseLink(client)
        gate.open()

        try await passTime(until: .disconnected(.failed(.connectionRefused)), left, client)
        #expect(await comparison.reply == .failure(.connectionRefused))
        #expect(storedPlans.isEmpty)
    }

    /// `afterLoss`: while the comparison waits for the connection. It was not the comparison that the user stopped.
    @Test(arguments: [false, true])
    func disconnectEndsTheComparison(afterLoss: Bool) async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }
        if afterLoss {
            try await loseLink(client)
            gate.open()
            try await settle()
        }
        #expect(await client.ask(.disconnect(left.spec.id)) == .done)
        gate.open()

        #expect(await comparison.reply == .failure(.connectionLost))
        #expect(storedPlans.isEmpty)
        #expect(left.server.connects == 1)
    }

    @Test func aComparisonThatWaitsForAConnectionCanBeCancelled() async throws {
        try await makeTrees()
        let client = try await connect()
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { gate.waiterCount == 1 }
        try await loseLink(client)
        gate.open()
        try await settle()

        #expect(await client.ask(.cancelRequest(comparison.id)) == .done)
        #expect(await comparison.reply == .failure(.cancelled))

        // The connection comes back for the others.
        try await passTime(until: .connected, left, client)
        #expect(await client.ask(.list(spec.left, cursor: nil)) == .list(batchCount: 1))
        #expect(storedPlans.isEmpty)
    }

    /// The left side is slow, and nothing uses the right one meanwhile.
    @Test func aSideThatWasDisconnectedAsIdleIsConnectedAgain() async throws {
        try await makeTrees()
        let client = try await connect { $0.idleDisconnectSeconds = 5 }
        let gate = left.hold(.list(2))
        let comparison = client.post(.syncCompare(spec))
        try await waitUntil { [right] in gate.waiterCount == 1 && right.listings == 2 }

        try await passTime(until: .disconnected(.idle), right, client)
        try await waitUntil { [right] in right.server.openSessions.isEmpty }
        #expect(!comparison.isAnswered)
        gate.open()

        let plan = try await plan(comparison)
        #expect(plan.reconnectedDuringCompare)
        #expect(try await rows(of: plan.id, client) == Self.rows)
        #expect(
            client.states(right.spec.id) == [
                .connecting, .connected, .disconnected(.idle), .connecting, .connected,
            ])
        #expect(client.states(left.spec.id) == [.connecting, .connected])
    }
}

/// One connection: a fake server, and files that outlive its sessions.
private final class Remote: Sendable {
    /// With its number, from 1 for the first of its kind.
    enum Call: Equatable {
        case list(Int)
        case stat(Int)

        var isListing: Bool { if case .list = self { true } else { false } }
    }

    let server = FakeServer()
    let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
    let files: InMemoryFileSystem
    /// Runs in every listing and every `stat`, before they are answered.
    let beforeCall = Mutex<@Sendable (Call) async throws -> Void>({ _ in })
    private let counts = Mutex((listings: 0, stats: 0))

    init(precision: Timestamp.Precision = .nanosecond) {
        files = InMemoryFileSystem(id: .connection(spec.id), timestampPrecision: precision)
    }

    var listings: Int { counts.withLock { $0.listings } }

    /// This call waits for the gate. `isDeaf`: also when it is cancelled.
    func hold(_ held: Call, isDeaf: Bool = false) -> Gate {
        let gate = Gate()
        beforeCall.withLock {
            $0 = { call in
                guard call == held else { return }
                if isDeaf { await gate.waitDeaf() } else { try await gate.wait() }
            }
        }
        return gate
    }

    func makeLink() throws -> any BackendLink { Link(link: try server.makeLink(pin: nil), remote: self) }

    fileprivate func willAnswer(isListing: Bool) async throws {
        let call: Call = counts.withLock {
            if isListing {
                $0.listings += 1
                return .list($0.listings)
            }
            $0.stats += 1
            return .stat($0.stats)
        }
        try await beforeCall.withLock { $0 }(call)
    }

    private struct Link: BackendLink {
        let link: any BackendLink
        let remote: Remote

        func connect(prompts: ConnectionPrompts) async throws { try await link.connect(prompts: prompts) }
        func waitForLoss() async -> VFSError { await link.waitForLoss() }
        func close() async { await link.close() }

        func openSession() async throws -> BackendSession {
            let session = try await link.openSession()
            // The time that an operation takes tells which one it is.
            let (listing, stat) = (Duration.seconds(1), Duration.seconds(2))
            let files = FaultyFileSystem(
                remote.files,
                faults: [
                    .delay(.capabilities, by: .zero), .delay(.stat, by: stat), .delay(.list, by: listing),
                ]
            ) { [remote] time in
                // Fails when the session is closed.
                _ = try await session.fileSystem.capabilities(at: .root)
                if time == .zero { return }
                try await remote.willAnswer(isListing: time == listing)
                _ = try await session.fileSystem.capabilities(at: .root)
            }
            return BackendSession(fileSystem: files, close: session.close)
        }
    }
}

extension Client {
    fileprivate var progress: [SyncCompareProgress] {
        events.compactMap { if case .syncCompareProgress(let progress) = $0 { progress } else { nil } }
    }

    /// Of one connection, in their order.
    fileprivate func states(_ id: ConnectionID) -> [ConnectionState] {
        events.compactMap {
            if case .connectionStateChanged(let change) = $0, change.connection == id { change.state } else { nil }
        }
    }
}
