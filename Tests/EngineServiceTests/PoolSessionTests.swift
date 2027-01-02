import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// The transfer sessions and the browse session of a connection that stands.
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Engine_PoolSessions {
    private static let connected: [ConnectionState] = [.connecting, .connected]

    // MARK: Transfer sessions

    @Test func theyOpenOnDemandUpToTheLimit() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected { $0.maxTransferSessions = 2 }
        #expect(harness.server.opened == 1)
        let leases = try await harness.openTransfers(2, id)
        #expect(harness.server.opened == 3)
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
        // The pool refused it, not the server.
        #expect(harness.status(id).transferSlots == 2)
        await leases[0].close()
        _ = try await harness.openTransfers(1, id)
        #expect(harness.server.opened == 3)
    }

    @Test func theyCloseAfterSixtySecondsWithoutUse() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let leases = try await harness.openTransfers(2, id)
        await leases[0].close()
        try await harness.clock.waitForSleep(.seconds(60))
        harness.clock.advance(by: .seconds(59))
        try await harness.settle()
        #expect(harness.server.openSessions.count == 3)
        harness.clock.advance(by: .seconds(1))
        try await waitUntil { harness.server.openSessions.count == 2 }
        // The one that is leased stays, however long it takes.
        harness.clock.advance(by: .seconds(600))
        try await harness.settle()
        #expect(harness.server.openSessions.count == 2)
        _ = try await leases[1].fileSystem.stat(.root, followSymlinks: false)
        #expect(harness.states(id) == Self.connected)
    }

    @Test func oneThatIsLeasedAgainInTimeStays() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        await (try await harness.openTransfers(1, id))[0].close()
        try await harness.clock.waitForSleep(.seconds(60))
        let lease = try await harness.openTransfers(1, id)[0]
        #expect(!harness.clock.sleeps.contains(.seconds(60)))
        harness.clock.advance(by: .seconds(120))
        _ = try await lease.fileSystem.stat(.root, followSymlinks: false)
        #expect(harness.server.opened == 2)
    }

    @Test func aLeaseClosesOnce() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected { $0.maxTransferSessions = 1 }
        let first = try await harness.openTransfers(1, id)[0]
        await first.close()
        let second = try await harness.openTransfers(1, id)[0]
        // It is the same session, but no longer this lease.
        await first.close()
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
        await second.close()
        _ = try await harness.openTransfers(1, id)
    }

    @Test(arguments: ["gone", "slow", "hang"])
    func aBrokenSessionIsNotHandedOutAgain(name: String) async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        let request = Task { _ = try await lease.fileSystem.stat(.named(name), followSymlinks: false) }
        if name == "hang" { request.cancel() }
        _ = await request.result
        await lease.close()
        try await waitUntil { harness.server.closedSessions == [2] }
        let next = try await harness.openTransfers(1, id)[0]
        #expect(harness.server.openSessions == [1, 3])
        _ = try await next.fileSystem.stat(.root, followSymlinks: false)
        // It was lost alone.
        #expect(harness.states(id) == Self.connected)
    }

    /// FTP ends the session with an error that says nothing of it, such as `serverBusy`.
    @Test func aSessionThatTheBackendKnowsToBeLostIsNotHandedOutAgain() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        harness.server.set { $0.lost = [2] }
        await lease.close()
        let next = try await harness.openTransfers(1, id)[0]
        _ = try await next.fileSystem.stat(.root, followSymlinks: false)
        #expect(harness.server.state.withLock { $0.requests }.last == 3)
        try await waitUntil { harness.server.state.withLock { $0.closeCalls } == [2] }
        #expect(harness.states(id) == Self.connected)
    }

    @Test func aSessionThatIsStillReadIsNotHandedOutAgain() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        let source = try await lease.fileSystem.openRead(.named("a"), offset: 0)
        await lease.close()
        _ = try await harness.openTransfers(1, id)
        #expect(harness.server.opened == 3)
        await source.close()
    }

    @Test func aRefusedSessionLowersTheLimitForGood() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.sessionLimit = 3 }
        let id = try await harness.connected()
        let leases = try await harness.openTransfers(2, id)
        #expect(harness.status(id).transferSlots == 4)
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
        #expect(harness.status(id).transferSlots == 2)
        #expect(harness.states(id) == Self.connected)
        for lease in leases { await lease.close() }
        harness.server.set { $0.sessionLimit = 10 }

        // Also after a reconnection.
        harness.server.links[0].lose()
        try await harness.clock.waitForSleep(.seconds(1))
        harness.clock.advance(by: .seconds(1))
        try await harness.waitForState(.connected, id)
        #expect(harness.status(id).transferSlots == 2)
        // But not after the connection was closed.
        harness.server.set { $0.connectSteps = [] }
        await harness.pools.disconnect(id)()
        #expect(!harness.status(id).isConnected)
    }

    @Test func aNewConnectionHasTheWholeLimitAgain() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.sessionLimit = 1 }
        try await harness.connect(spec).value
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, spec.id) }
        // Never below one: with none the queue would wait for ever.
        #expect(harness.status(spec.id).transferSlots == 1)
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, spec.id) }
        #expect(harness.status(spec.id).transferSlots == 1)
        await harness.pools.disconnect(spec.id)()
        try await harness.connect(spec).value
        #expect(harness.status(spec.id).transferSlots == 4)
    }

    @Test func openingsUnderWayRaiseTheLimitAgain() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let gates = [Gate(), Gate()]
        harness.server.set { $0.openSteps = gates.map { .waitDeaf($0) } }
        let openings = (0..<2).map { _ in Task { try await harness.pools.openTransferSession(.connection(id)) } }
        try await waitUntil { gates.allSatisfy { $0.waiterCount == 1 } }
        harness.server.set { $0.openSteps = [.fail(.serverBusy())] }
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
        #expect(harness.status(id).transferSlots == 1)
        for gate in gates { gate.open() }
        for opening in openings { _ = try await opening.value }
        #expect(harness.status(id).transferSlots == 2)
    }

    @Test func closedLeasesMakeRoomAtOnce() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        for _ in 0..<20 {
            let leases = try await harness.openTransfers(4, id)
            for lease in leases { await lease.close() }
        }
        #expect(harness.server.opened == 5)
    }

    @Test func brokenLeasesMakeRoomAtOnceAlthoughTheirClosingHangs() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let leases = try await harness.openTransfers(4, id)
        let gate = Gate()
        harness.server.set { $0.closingGate = gate }
        for lease in leases {
            _ = try? await lease.fileSystem.stat(.named("gone"), followSymlinks: false)
            await lease.close()
        }
        let openings = (0..<4).map { _ in Task { try await harness.pools.openTransferSession(.connection(id)) } }
        // They give the old ones a second to end.
        try await waitUntil { harness.clock.sleeps.count { $0 == .seconds(1) } == 4 }
        #expect(harness.server.opened == 5)
        harness.clock.advance(by: .seconds(1))
        for opening in openings { _ = try await opening.value }
        #expect(harness.status(id).transferSlots == 4)
        gate.open()
        try await waitUntil { harness.server.openSessions.count == 5 }
    }

    @Test func aNewSessionWaitsForOneThatIsClosing() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.sessionLimit = 2 }
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        _ = try? await lease.fileSystem.stat(.named("gone"), followSymlinks: false)
        let gate = Gate()
        harness.server.set { $0.closingGate = gate }
        await lease.close()
        let next = Task { try await harness.pools.openTransferSession(.connection(id)) }
        try await waitUntil { harness.clock.sleeps.contains(.seconds(1)) }
        gate.open()
        _ = try await next.value
        #expect(harness.status(id).transferSlots == 4)
    }

    @Test(arguments: [false, true])
    func aCancelledCallerLeaksNoSession(isDeaf: Bool) async throws {
        let harness = PoolHarness()
        let id = try await harness.connected { $0.maxTransferSessions = 1 }
        let gate = Gate()
        harness.server.set { $0.openSteps = [isDeaf ? .waitDeaf(gate) : .wait(gate)] }
        let caller = Task { try await harness.pools.openTransferSession(.connection(id)) }
        try await waitUntil { gate.waiterCount == 1 }
        caller.cancel()
        await #expect(throws: VFSError.cancelled) { try await caller.value }
        // Its place is free, although the server has not answered yet.
        let next = Task { try await harness.pools.openTransferSession(.connection(id)) }
        if isDeaf { try await waitUntil { harness.clock.sleeps.contains(.seconds(1)) } }
        gate.open()
        _ = try await next.value
        try await waitUntil { harness.server.openSessions.count == 2 }
        #expect(harness.states(id) == Self.connected)
    }

    @Test(arguments: [
        VFSError.authenticationFailed(reason: "wrong password"), .hostKeyRejected,
        .certificateRejected(reason: "changed"),
    ])
    func aRefusedLoginOfAnExtraSessionEndsTheConnection(error: VFSError) async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.set { $0.openSteps = [.fail(error)] }
        await #expect(throws: error) { try await harness.openTransfers(1, id) }
        #expect(harness.states(id) == Self.connected + [.disconnected(.failed(error))])
        await #expect(throws: VFSError.connectionLost) { try await harness.openTransfers(1, id) }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id) }
        #expect(harness.server.opened == 1)
        #expect(harness.server.connects == 1)
    }

    // MARK: The browse session

    /// As FTP: the session is of no use afterwards.
    @Test func aCancelledRequestGetsANewBrowseSession() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.breaksOnCancel = true }
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        let events = harness.app.log.values.count
        for _ in 0..<3 {
            let request = Task { try await harness.stat(id, "hang") }
            try await harness.settle()
            request.cancel()
            await #expect(throws: VFSError.cancelled) { try await request.value }
            try await harness.stat(id)
        }
        _ = try await lease.fileSystem.stat(.root, followSymlinks: false)
        try await waitUntil { harness.server.openSessions.count == 2 }
        #expect(harness.app.log.values.count == events)
        #expect(harness.status(id).isConnected)
    }

    @Test func aRetiredBrowseSessionServesItsOtherRequests() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let other = try await harness.pools.fileSystem(id).openRead(.named("a"), offset: 0)
        await #expect(throws: VFSError.timedOut) { try await harness.stat(id, "slow") }
        // Those that come together share the new one.
        try await withThrowingTaskGroup { group in
            for _ in 0..<5 { group.addTask { try await harness.stat(id) } }
            try await group.waitForAll()
        }
        #expect(harness.server.openSessions == [1, 2])
        await other.close()
        try await waitUntil { harness.server.openSessions == [2] }
        #expect(harness.states(id) == Self.connected)
    }

    @Test func aFileSystemInHandWorksAfterItsSessionWasRetired() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let inHand = try await harness.pools.fileSystem(id)
        await #expect(throws: VFSError.timedOut) { try await harness.stat(id, "slow") }
        try await harness.settle()
        _ = try await inHand.stat(.root, followSymlinks: false)
    }

    @Test func aLostBrowseSessionIsReplaced() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        let gate = Gate()
        harness.server.set { $0.openSteps = [.wait(gate)] }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id, "gone") }
        try await waitUntil { gate.waiterCount == 1 }
        let request = Task { try await harness.stat(id) }
        gate.open()
        try await request.value
        _ = try await lease.fileSystem.stat(.root, followSymlinks: false)
        #expect(harness.states(id) == Self.connected)
        #expect(harness.server.opened == 3)
        #expect(harness.server.connects == 1)
    }

    @Test func aRefusedReplacementIsTriedAgain() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        await #expect(throws: VFSError.timedOut) { try await harness.stat(id, "slow") }
        harness.server.set { $0.openSteps = [.fail(.serverBusy())] }
        await #expect(throws: VFSError.serverBusy()) { try await harness.stat(id) }
        try await harness.stat(id)
        #expect(harness.states(id) == Self.connected)
        // The limit is that of the transfer sessions.
        #expect(harness.status(id).transferSlots == 4)
    }

    @Test(arguments: [VFSError.connectionLost, .timedOut, .connectionRefused])
    func aFailedReplacementIsALoss(error: VFSError) async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.set { $0.openSteps = [.fail(error)] }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id, "gone") }
        try await harness.waitForState(.reconnecting(attempt: 1), id)
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id) }
    }

    @Test func aWrongPasswordOfTheReplacementEndsTheConnection() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let error = VFSError.authenticationFailed(reason: "wrong password")
        harness.server.set { $0.openSteps = [.fail(error)] }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id, "gone") }
        try await harness.waitForState(.disconnected(.failed(error)), id)
    }

    @Test func anErrorOfARetiredSessionChangesNothing() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let old = try await harness.pools.fileSystem(id)
        await #expect(throws: VFSError.timedOut) { try await harness.stat(id, "slow") }
        try await harness.stat(id)
        await #expect(throws: VFSError.connectionLost) { try await old.stat(.named("gone"), followSymlinks: false) }
        try await harness.stat(id)
        #expect(harness.server.opened == 2)
        #expect(harness.states(id) == Self.connected)
    }

    @Test func aCancelledRequestThatWaitsForASession() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        await #expect(throws: VFSError.timedOut) { try await harness.stat(id, "slow") }
        let gate = Gate()
        harness.server.set { $0.openSteps = [.wait(gate)] }
        let request = Task { try await harness.stat(id) }
        try await waitUntil { gate.waiterCount == 1 }
        request.cancel()
        await #expect(throws: VFSError.cancelled) { try await request.value }
        gate.open()
        try await harness.stat(id)
        #expect(harness.server.opened == 2)
    }

    // MARK: Errors that end a session

    enum Role: CaseIterable {
        case browse, leased, idle
    }

    @Test(
        arguments: Role.allCases,
        [
            ("garbled", VFSError.protocolViolation(detail: "garbled")), ("slow", .timedOut), ("gone", .connectionLost),
        ])
    func aSessionThatEndedIsClosedOnceAndNeverUsedAgain(role: Role, failure: (name: String, error: VFSError))
        async throws
    {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let old: Int
        switch role {
        case .browse:
            old = 1
            await #expect(throws: failure.error) { try await harness.stat(id, failure.name) }
            try await harness.stat(id)
        case .leased, .idle:
            old = 2
            let lease = try await harness.openTransfers(1, id)[0]
            if role == .idle { await lease.close() }
            await #expect(throws: failure.error) {
                try await lease.fileSystem.stat(.named(failure.name), followSymlinks: false)
            }
            await lease.close()
            let next = try await harness.openTransfers(1, id)[0]
            _ = try await next.fileSystem.stat(.root, followSymlinks: false)
        }
        let requests = harness.server.state.withLock { $0.requests }
        #expect(requests.last == old + 1, "\(requests)")
        try await waitUntil { harness.server.state.withLock { $0.closeCalls } == [old] }
        try await harness.settle()
        #expect(harness.server.state.withLock { $0.closeCalls } == [old])
        // The link was not taken for lost.
        #expect(harness.states(id) == Self.connected)
        #expect(harness.server.links.count == 1)
        #expect(harness.server.connects == 1)
    }
}
