import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// What follows when the link is lost.
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Engine_PoolReconnection {
    private static let connected: [ConnectionState] = [.connecting, .connected]

    /// Waits for the delay before the next attempt, and lets it pass.
    private func passDelay(_ seconds: Double, _ harness: PoolHarness) async throws {
        try await harness.clock.waitForSleep(.seconds(seconds))
        harness.clock.advance(by: .seconds(seconds))
    }

    @Test func aLostLinkComesBack() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        harness.server.links[0].lose()
        try await harness.waitForState(.reconnecting(attempt: 1), id)
        #expect(!harness.status(id).isConnected)
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id) }
        await #expect(throws: VFSError.connectionLost) { try await harness.pools.browseSession(.connection(id)) }
        await #expect(throws: VFSError.connectionLost) { try await harness.openTransfers(1, id) }
        try await waitUntil { harness.server.openSessions.isEmpty }
        try await passDelay(1, harness)
        try await harness.waitForState(.connected, id)
        #expect(harness.states(id) == Self.connected + [.reconnecting(attempt: 1), .connected])
        // The same link, which has the secret, with new sessions.
        #expect(harness.server.links.count == 1)
        await lease.close()
        try await harness.stat(id)
        #expect(harness.server.openSessions == [3])

        // The counter starts again.
        harness.server.links[0].lose()
        try await harness.waitForState(.reconnecting(attempt: 1), id)
        try await passDelay(1, harness)
        try await harness.waitForState(.connected, id)
    }

    @Test(arguments: [0.8, 1, 1.2])
    func theDelaysAndTheEnd(factor: Double) async throws {
        let harness = PoolHarness({ $0.reconnectAttempts = 7 }, delayFactor: factor)
        let id = try await harness.connected()
        let last = VFSError.hostNotFound("example.org")
        harness.server.set {
            $0.connectSteps = Array(repeating: .fail(.connectionRefused), count: 6) + [.fail(last)]
        }
        harness.server.links[0].lose()
        for (index, seconds) in [1, 2, 4, 8, 16, 30, 30].enumerated() {
            try await harness.waitForState(.reconnecting(attempt: index + 1), id)
            try await waitUntil { !harness.clock.sleeps.isEmpty }
            let delay = Duration.seconds(seconds) * factor
            #expect(harness.clock.sleeps == [delay])
            #expect(harness.server.connects == index + 1)
            harness.clock.advance(by: delay)
        }
        try await harness.waitForState(.disconnected(.failed(last)), id)
        #expect(harness.server.connects == 8)
        let attempts = (1...7).map { ConnectionState.reconnecting(attempt: $0) }
        #expect(harness.states(id) == Self.connected + attempts + [.disconnected(.failed(last))])
        try await waitUntil { harness.server.links[0].isClosed }
    }

    @Test func itStopsAfterSixAttempts() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.set { $0.connectSteps = Array(repeating: .fail(.connectionRefused), count: 6) }
        harness.server.links[0].lose()
        for seconds in [1.0, 2, 4, 8, 16, 30] { try await passDelay(seconds, harness) }
        try await harness.waitForState(.disconnected(.failed(.connectionRefused)), id)
        #expect(harness.server.connects == 7)
    }

    @Test func withoutAttemptsOrWithoutTheOptionALossIsFinal() async throws {
        let none = PoolHarness { $0.reconnectAttempts = 0 }
        let first = try await none.connected()
        none.server.links[0].lose(.timedOut)
        try await none.waitForState(.disconnected(.failed(.timedOut)), first)
        #expect(none.states(first) == Self.connected + [.disconnected(.failed(.timedOut))])

        let off = PoolHarness()
        let second = try await off.connected { $0.reconnectAutomatically = false }
        off.server.links[0].lose()
        try await off.waitForState(.disconnected(.failed(.connectionLost)), second)
        #expect(off.states(second) == Self.connected + [.disconnected(.failed(.connectionLost))])
    }

    /// As S3 when the session token has expired: the next connect asks again.
    @Test func aLoginThatTheServerRefusesLaterEndsTheConnectionAtOnce() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let error = VFSError.authenticationFailed(reason: "ExpiredToken")
        harness.server.links[0].lose(error)
        try await harness.waitForState(.disconnected(.failed(error)), id)
        #expect(harness.states(id) == Self.connected + [.disconnected(.failed(error))])
        #expect(harness.server.connects == 1)
    }

    @Test(arguments: [
        VFSError.authenticationFailed(reason: "wrong password"), .hostKeyRejected,
        .certificateRejected(reason: "changed"), .cancelled,
    ])
    func someErrorsStopItAtOnce(error: VFSError) async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.set { $0.connectSteps = [.fail(error)] }
        harness.server.links[0].lose()
        try await passDelay(1, harness)
        try await harness.waitForState(.disconnected(.failed(error)), id)
        #expect(
            harness.states(id) == Self.connected + [.reconnecting(attempt: 1), .disconnected(.failed(error))])
        #expect(harness.server.connects == 2)
        try await waitUntil { harness.clock.sleeps.isEmpty }
    }

    @Test func itNeverAsksForATrustDecision() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.set { $0.connectSteps = [.askAboutHostKey] }
        harness.server.links[0].lose()
        try await passDelay(1, harness)
        // Not the `connectionLost` that the link makes of it.
        try await harness.waitForState(.disconnected(.failed(.hostKeyRejected)), id)
        #expect(harness.app.log.values.filter(\.isRequest).isEmpty)
        #expect(harness.server.connects == 2)
    }

    @Test func aManualConnectStartsAtOnce() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        harness.server.set { $0.connectSteps = [.fail(.connectionRefused), .askForPassword] }
        harness.server.links[0].lose()
        try await passDelay(1, harness)
        try await harness.waitForState(.reconnecting(attempt: 2), spec.id)
        let connect = harness.connect(spec)
        let question = await harness.app.nextQuestion()
        try harness.givePassword(question.id)
        try await connect.value
        #expect(harness.states(spec.id).suffix(3) == [.reconnecting(attempt: 2), .connecting, .connected])
        #expect(harness.server.links.count == 1)
        harness.server.links[0].lose()
        try await harness.waitForState(.reconnecting(attempt: 1), spec.id)
    }

    @Test func aFailedManualConnectStartsTheReconnectionAnew() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        harness.server.set { $0.connectSteps = [.fail(.connectionRefused), .fail(.hostNotFound("example.org"))] }
        harness.server.links[0].lose()
        try await passDelay(1, harness)
        try await harness.waitForState(.reconnecting(attempt: 2), spec.id)
        await #expect(throws: VFSError.hostNotFound("example.org")) { try await harness.connect(spec).value }
        #expect(
            harness.states(spec.id).suffix(3) == [
                .reconnecting(attempt: 2), .connecting, .reconnecting(attempt: 1),
            ])
        try await passDelay(1, harness)
        try await harness.waitForState(.connected, spec.id)
        #expect(harness.server.links.count == 1)
    }

    @Test func aRefusedLoginOfAManualConnectIsFinal() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        let error = VFSError.authenticationFailed(reason: "wrong password")
        harness.server.set { $0.connectSteps = [.fail(error)] }
        harness.server.links[0].lose()
        try await harness.waitForState(.reconnecting(attempt: 1), spec.id)
        await #expect(throws: error) { try await harness.connect(spec).value }
        #expect(harness.states(spec.id).last == .disconnected(.failed(error)))
    }

    /// The attempt under way must neither win nor leave a session behind.
    @Test func aManualConnectDuringAnAttempt() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        let gate = Gate()
        harness.server.set { $0.openSteps = [.waitDeaf(gate)] }
        harness.server.links[0].lose()
        try await passDelay(1, harness)
        try await waitUntil { gate.waiterCount == 1 }
        let connect = harness.connect(spec)
        gate.open()
        try await connect.value
        #expect(harness.states(spec.id) == Self.connected + [.reconnecting(attempt: 1), .connecting, .connected])
        try await waitUntil { harness.server.openSessions.count == 1 }
        try await harness.stat(spec.id)
    }

    @Test func aLinkWithoutALossSignal() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.hasLossSignal = false }
        let id = try await harness.connected()
        try await harness.stat(id)
        harness.server.set { $0.openSteps = [.fail(.connectionLost)] }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(id, "gone") }
        try await harness.waitForState(.reconnecting(attempt: 1), id)
        try await passDelay(1, harness)
        try await harness.waitForState(.connected, id)
        try await harness.stat(id)
        await harness.pools.disconnect(id)()
        #expect(harness.server.openSessions.isEmpty)
    }

    /// Only transfers run, so no request of the browse session tells.
    @Test(arguments: [VFSError.connectionLost, .timedOut, .connectionRefused])
    func aTransferNoticesALossWithoutASignal(error: VFSError) async throws {
        let harness = PoolHarness()
        harness.server.set { $0.hasLossSignal = false }
        let id = try await harness.connected()
        harness.server.set { $0.openSteps = [.fail(error), .fail(error)] }
        await #expect(throws: error) { try await harness.openTransfers(1, id) }
        try await harness.waitForState(.reconnecting(attempt: 1), id)
        try await passDelay(1, harness)
        try await harness.waitForState(.connected, id)
        _ = try await harness.openTransfers(1, id)
    }

    @Test func aTransferSessionThatFailsAloneIsNoLoss() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.hasLossSignal = false }
        let id = try await harness.connected()
        harness.server.set { $0.openSteps = [.fail(.timedOut)] }
        await #expect(throws: VFSError.timedOut) { try await harness.openTransfers(1, id) }
        try await harness.stat(id)
        _ = try await harness.openTransfers(1, id)
        #expect(harness.states(id) == Self.connected)
    }

    /// Nothing may keep the link, which can hold a secret, or a pool that nobody has any more.
    @Test func theLinkAndThePoolsGoAway() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        weak let link = harness.server.links[0]
        harness.server.set { $0.links = [] }
        #expect(link != nil)
        await harness.pools.disconnect(id)()
        try await waitUntil { [weak link] in link == nil }

        weak let pools = try await abandonedPools()
        try await waitUntil { [weak pools] in pools == nil }
    }

    private func abandonedPools() async throws -> ConnectionPools {
        let harness = PoolHarness()
        let id = try await harness.connected()
        await (try await harness.openTransfers(1, id))[0].close()
        return harness.pools
    }
}
