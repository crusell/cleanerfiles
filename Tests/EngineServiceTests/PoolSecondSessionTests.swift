import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// The second session of a copy within one connection (transfers.md section 4.1).
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Engine_PoolSecondSession {
    private static let refusal = VFSError.unsupported(operation: "copy within one connection")

    private func second(_ harness: PoolHarness, _ id: ConnectionID) async throws -> TransferSession {
        try await harness.pools.openSecondTransferSession(.connection(id))
    }

    /// The number of the server's session behind a lease.
    private func number(_ harness: PoolHarness, _ lease: TransferSession) async throws -> Int? {
        _ = try await lease.fileSystem.stat(.root, followSymlinks: false)
        return harness.server.state.withLock { $0.requests.last }
    }

    @Test(arguments: [(1, true), (2, false), (8, false)])
    func theStatusSaysWhetherASessionDoesOneThingAtATime(operations: Int, expected: Bool) async throws {
        let harness = PoolHarness()
        harness.server.set { $0.capabilities.maxConcurrentOperations = operations }
        let id = try await harness.connected()
        #expect(harness.status(id).doesOneThingAtATime == expected)
        #expect(!harness.pools.status(of: .local).doesOneThingAtATime)
    }

    @Test func itGoesOneAboveALimitOfOneAndChangesNothing() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected { $0.maxTransferSessions = 1 }
        // The second time both sessions are there already.
        for _ in 0..<2 {
            let first = try await harness.openTransfers(1, id)[0]
            let other = try await second(harness, id)
            #expect(try await number(harness, first) != number(harness, other))
            #expect(harness.status(id).transferSlots == 1)
            await #expect(throws: VFSError.serverBusy()) { try await second(harness, id) }
            await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
            await first.close()
            // The other one still counts.
            await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
            await other.close()
        }
        #expect(harness.server.opened == 3)
        // Two are idle, but only one is to be had.
        let only = try await harness.openTransfers(1, id)[0]
        await #expect(throws: VFSError.serverBusy()) { try await harness.openTransfers(1, id) }
        await only.close()
        #expect(harness.status(id).transferSlots == 1)
        #expect(harness.server.opened == 3)
    }

    @Test func aHigherLimitHasNoException() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected { $0.maxTransferSessions = 2 }
        let first = try await harness.openTransfers(1, id)[0]
        let other = try await second(harness, id)
        #expect(try await number(harness, first) != number(harness, other))
        await #expect(throws: VFSError.serverBusy()) { try await second(harness, id) }
        #expect(harness.status(id).transferSlots == 2)
    }

    @Test(arguments: [1, 4])
    func aServerThatRefusesItLowersTheLimit(limit: Int) async throws {
        let harness = PoolHarness()
        // One to browse and one to transfer.
        harness.server.set { $0.sessionLimit = 2 }
        let id = try await harness.connected { $0.maxTransferSessions = limit }
        let first = try await harness.openTransfers(1, id)[0]
        await #expect(throws: Self.refusal) { try await second(harness, id) }
        #expect(harness.status(id).transferSlots == 1)
        await first.close()
        _ = try await harness.openTransfers(1, id)
        #expect(harness.server.opened == 2)
    }

    /// Not a login for each of a thousand files.
    @Test func aRefusalCountsForAMinute() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.sessionLimit = 2 }
        let id = try await harness.connected { $0.maxTransferSessions = 1 }
        _ = try await harness.openTransfers(1, id)
        await #expect(throws: Self.refusal) { try await second(harness, id) }
        // There is room now, but nobody asks.
        harness.server.set { $0.sessionLimit = 3 }
        harness.clock.advance(by: .milliseconds(59_999))
        await #expect(throws: Self.refusal) { try await second(harness, id) }
        #expect(harness.server.opened == 2)
        harness.clock.advance(by: .milliseconds(1))
        _ = try await second(harness, id)
        #expect(harness.server.opened == 3)
    }

    /// With others in use there can be room later.
    @Test func aRefusalBesideOtherRunsIsTriedAgain() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.sessionLimit = 3 }
        let id = try await harness.connected { $0.maxTransferSessions = 4 }
        let transfers = try await harness.openTransfers(2, id)
        await #expect(throws: VFSError.serverBusy()) { try await second(harness, id) }
        #expect(harness.status(id).transferSlots == 2)
        await transfers[1].close()
        _ = try await second(harness, id)
    }

    @Test func itNeedsAConnection() async throws {
        let harness = PoolHarness()
        await #expect(throws: VFSError.connectionLost) { try await second(harness, ConnectionID()) }
        await (try await harness.pools.openSecondTransferSession(.local)).close()
    }
}
