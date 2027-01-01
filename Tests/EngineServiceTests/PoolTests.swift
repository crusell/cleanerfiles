import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

private let wrongPassword = VFSError.authenticationFailed(reason: "wrong password")

/// Connecting, disconnecting, the status and the idle disconnect.
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Engine_Pool {
    // MARK: Connect

    @Test func aConnectOpensTheBrowseSession() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec, pin: Data([1])).value
        #expect(harness.states(spec.id) == [.connecting, .connected])
        #expect(harness.status(spec.id).isConnected)
        #expect(harness.server.openSessions == [1])
        #expect(harness.server.state.withLock { $0.pins } == [Data([1])])
        try await harness.stat(spec.id)
        #expect(harness.server.opened == 1)
    }

    @Test func aFailedConnectIsNotRepeated() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.fail(.connectionRefused)] }
        await #expect(throws: VFSError.connectionRefused) { try await harness.connect(spec).value }
        #expect(harness.states(spec.id) == [.connecting, .disconnected(.failed(.connectionRefused))])
        try await waitUntil { harness.server.links.map(\.isClosed) == [true] && harness.clock.sleeps.isEmpty }
        await #expect(throws: VFSError.connectionLost) { try await harness.stat(spec.id) }

        // The next one has a link of its own.
        try await harness.connect(spec).value
        #expect(harness.server.links.count == 2)
        #expect(harness.states(spec.id).suffix(2) == [.connecting, .connected])
    }

    @Test func withoutABackendNothingStays() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.makeError = .unsupported(operation: "connect") }
        await #expect(throws: VFSError.unsupported(operation: "connect")) { try await harness.connect(spec).value }
        await harness.pools.disconnect(spec.id)()
        #expect(harness.app.log.values.isEmpty)
        #expect(!harness.status(spec.id).isConnected)
    }

    @Test func joinedConnectsAskOnce() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let first = harness.connect(spec)
        let second = harness.connect(spec)
        let request = Task { try await harness.stat(spec.id) }
        let question = await harness.app.nextQuestion()
        try harness.givePassword(question.id)
        try await first.value
        try await second.value
        try await request.value
        #expect(harness.app.log.values.filter(\.isRequest).count == 1)
        #expect(harness.server.connects == 1)
        #expect(harness.states(spec.id) == [.connecting, .connected])
    }

    @Test func onlyTheLastCallerEndsTheAttempt() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let first = harness.connect(spec)
        let second = harness.connect(spec)
        let question = await harness.app.nextQuestion()
        first.cancel()
        await #expect(throws: VFSError.cancelled) { try await first.value }
        #expect(harness.states(spec.id) == [.connecting])
        second.cancel()
        await #expect(throws: VFSError.cancelled) { try await second.value }
        #expect(harness.states(spec.id) == [.connecting, .disconnected(.failed(.cancelled))])
        #expect(await harness.app.nextCancelled() == question.id)
    }

    @Test func aSecondConnectReportsConnectedAgain() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        try await harness.connect(spec).value
        #expect(harness.states(spec.id) == [.connecting, .connected, .connected])
        #expect(harness.server.links.count == 1)
    }

    @Test func anotherSpecOrPinConnectsAnew() async throws {
        let harness = PoolHarness()
        var spec = PoolHarness.spec()
        try await harness.connect(spec).value
        spec.port = 2222
        try await harness.connect(spec).value
        let again: [ConnectionState] = [.disconnected(.requested), .connecting, .connected]
        #expect(harness.states(spec.id) == [.connecting, .connected] + again)
        try await harness.connect(spec, pin: Data([2])).value
        #expect(harness.states(spec.id) == [.connecting, .connected] + again + again)
        #expect(harness.server.links.map(\.isClosed) == [true, true, false])
        #expect(harness.server.openSessions == [3])
    }

    @Test func whatOnlyTheAppReadsKeepsTheConnection() async throws {
        let harness = PoolHarness()
        var spec = PoolHarness.spec()
        try await harness.connect(spec).value
        spec.name = "another"
        spec.groupID = UUID()
        spec.sortIndex = 7
        spec.isFavourite = true
        spec.localFolder = "~/folder"
        spec.syncWithICloud = true
        try await harness.connect(spec).value
        #expect(harness.states(spec.id) == [.connecting, .connected, .connected])
        #expect(harness.server.links.count == 1)
    }

    @Test func anotherSpecDuringAnAttempt() async throws {
        let harness = PoolHarness()
        var spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let first = harness.connect(spec)
        _ = await harness.app.nextQuestion()
        spec.port = 2222
        try await harness.connect(spec).value
        await #expect(throws: VFSError.cancelled) { try await first.value }
        #expect(harness.states(spec.id) == [.connecting, .disconnected(.requested), .connecting, .connected])
        #expect(harness.server.openSessions.count == 1)
    }

    @Test func anUnsavedHostKeyIsReportedAfterConnected() async throws {
        let harness = PoolHarness()
        harness.server.set { $0.connectSteps = [.hostKeyNotSaved] }
        let id = try await harness.connected()
        let notice = ConnectionNotice(connection: id, kind: .hostKeyNotSaved(host: "example.org", port: 22))
        #expect(
            harness.app.log.values.suffix(2) == [
                .event(.connectionStateChanged(ConnectionStateChange(connection: id, state: .connected))),
                .event(.connectionNotice(notice)),
            ])
    }

    // MARK: Status

    @Test func theStatusFollowsTheCapabilities() async throws {
        for (read, write, many) in [(true, false, true), (false, true, false)] {
            let harness = PoolHarness()
            harness.server.set {
                $0.capabilities.resumeRead = read
                $0.capabilities.resumeWrite = write
                $0.capabilities.bulkRemove = many
            }
            let id = try await harness.connected { $0.maxTransferSessions = 3 }
            #expect(
                harness.status(id)
                    == SessionStatus(
                        isConnected: true, transferSlots: 3, canResumeRead: read, canResumeWrite: write,
                        canRemoveMany: many))
            #expect(!harness.statusChanges.values.isEmpty)
        }
    }

    @Test func fileSystemsWithoutAPool() async throws {
        let harness = PoolHarness()
        #expect(
            harness.pools.status(of: .local)
                == SessionStatus(
                    isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true,
                    canRemoveMany: false))
        _ = try await harness.pools.browseSession(.local)
        await (try await harness.pools.openTransferSession(.local)).close()

        let id = ConnectionID()
        let archive = FileSystemID.archive(container: Location(fileSystem: .connection(id), path: .root))
        for fileSystem in [FileSystemID.connection(id), archive] {
            #expect(!harness.pools.status(of: fileSystem).isConnected)
            await #expect(throws: VFSError.connectionLost) { try await harness.pools.browseSession(fileSystem) }
            await #expect(throws: VFSError.connectionLost) { try await harness.pools.openTransferSession(fileSystem) }
        }
        await #expect(throws: VFSError.connectionLost) { try await harness.pools.fileSystem(id) }
    }

    // MARK: Disconnect

    /// The limit is that of the roadmap: 1 s.
    private func measureDisconnect(_ harness: PoolHarness, _ id: ConnectionID, _ situation: String) async {
        let time = await ContinuousClock().measure { await harness.pools.disconnect(id)() }
        print("Pool: disconnect \(situation) took \(time)")
        #expect(time < .seconds(1))
        #expect(harness.states(id).last == .disconnected(.requested))
        #expect(harness.server.openSessions.isEmpty)
        #expect(!harness.server.links.map(\.isClosed).contains(false))
        #expect(!harness.status(id).isConnected)
    }

    @Test func disconnectClosesEverySession() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let leases = try await harness.openTransfers(3, id)
        await leases[0].close()
        #expect(harness.server.openSessions.count == 4)
        await measureDisconnect(harness, id, "with four sessions")
        await leases[1].close()
        // Once is enough.
        await harness.pools.disconnect(id)()
        #expect(harness.states(id) == [.connecting, .connected, .disconnected(.requested)])
        #expect(harness.clock.sleeps.isEmpty)
    }

    @Test func disconnectDuringAConnect() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        let gate = Gate()
        harness.server.set { $0.connectSteps = [.wait(gate)] }
        let connect = harness.connect(spec)
        try await waitUntil { gate.waiterCount == 1 }
        await measureDisconnect(harness, spec.id, "during a connect")
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        #expect(harness.states(spec.id) == [.connecting, .disconnected(.requested)])
    }

    @Test func disconnectWithAnOpenPrompt() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let connect = harness.connect(spec)
        let question = await harness.app.nextQuestion()
        await measureDisconnect(harness, spec.id, "with an open prompt")
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        #expect(await harness.app.nextCancelled() == question.id)
    }

    @Test func disconnectDuringTheDelay() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        harness.server.links[0].lose()
        try await harness.clock.waitForSleep(.seconds(1))
        await measureDisconnect(harness, id, "during a back-off delay")
        harness.clock.advance(by: .seconds(60))
        try await harness.settle()
        #expect(harness.server.connects == 1)
        #expect(harness.states(id).last == .disconnected(.requested))
    }

    /// Nothing in the fake listens to anybody here, so only the limit helps.
    @Test func disconnectDoesNotWaitLongerThanASecond() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let leases = try await harness.openTransfers(1, id)
        let gate = Gate()
        harness.server.set { $0.closingGate = gate }
        let end = harness.pools.disconnect(id)
        let disconnect = Task { await end() }
        try await harness.clock.waitForSleep(.seconds(1))
        harness.clock.advance(by: .seconds(1))
        await disconnect.value
        gate.open()
        _ = leases
    }

    /// The second one waits for the first too, whose time began earlier.
    @Test func aDisconnectDuringAnotherDoesNotWaitLongerThanASecond() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        let gate = Gate()
        harness.server.set { $0.closingGate = gate }
        let first = harness.pools.disconnect(spec.id)
        try await harness.clock.waitForSleep(.seconds(1))
        harness.clock.advance(by: .milliseconds(500))
        let connect = harness.connect(spec)
        let second = harness.pools.disconnect(spec.id)
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        try await waitUntil { harness.clock.sleeps.count { $0 == .seconds(1) } == 2 }
        harness.clock.advance(by: .milliseconds(500))
        await first()
        harness.clock.advance(by: .milliseconds(500))
        await second()
        gate.open()
    }

    @Test func aSessionThatArrivesAfterDisconnectIsClosed() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let gate = Gate()
        harness.server.set { $0.openSteps = [.waitDeaf(gate)] }
        let lease = Task { try await harness.pools.openTransferSession(.connection(id)) }
        try await waitUntil { gate.waiterCount == 1 }
        let end = harness.pools.disconnect(id)
        // The queue then waits for the connection, instead of failing the item.
        await #expect(throws: VFSError.connectionLost) { try await lease.value }
        gate.open()
        await end()
        #expect(harness.server.openSessions.isEmpty)
    }

    @Test func aDisconnectFollowedByAConnect() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        let gate = Gate()
        harness.server.set { $0.closingGate = gate }
        let end = harness.pools.disconnect(spec.id)
        let connect = harness.connect(spec)
        try await harness.waitForState(.disconnected(.requested), spec.id)
        try await harness.settle()
        // The files of the old link are still in use.
        #expect(harness.states(spec.id) == [.connecting, .connected, .disconnected(.requested)])
        gate.open()
        await end()
        try await connect.value
        #expect(
            harness.states(spec.id) == [
                .connecting, .connected, .disconnected(.requested), .connecting, .connected,
            ])
        #expect(harness.status(spec.id).isConnected)
        #expect(harness.server.openSessions == [2])
    }

    @Test func anUnknownConnectionIsDisconnectedWithoutAnEvent() async {
        let harness = PoolHarness()
        await harness.pools.disconnect(ConnectionID())()
        #expect(harness.app.log.values.isEmpty)
    }

    // MARK: Shutdown

    @Test func theShutdown() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let lease = try await harness.openTransfers(1, id)[0]
        let waiting = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let connect = harness.connect(waiting)
        _ = await harness.app.nextQuestion()

        let end = harness.pools.beginShutdown()
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        await #expect(throws: VFSError.cancelled) { try await harness.connect(PoolHarness.spec()).value }
        // What is in use goes on until the end.
        _ = try await lease.fileSystem.stat(.root, followSymlinks: false)
        #expect(harness.status(id).isConnected)
        let time = await ContinuousClock().measure { await end() }
        print("Pool: the shutdown took \(time)")
        #expect(time < .seconds(1))
        #expect(harness.server.openSessions.isEmpty)
        #expect(harness.states(id).last == .disconnected(.requested))

        harness.pools.begin(session: ObjectIdentifier(harness.key), transport: harness.app, settings: EngineSettings())
        _ = try await harness.connected()
    }

    @Test func theEndOfAShutdownLeavesALaterConnectionAlone() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        let end = harness.pools.beginShutdown()
        harness.pools.begin(session: ObjectIdentifier(harness.key), transport: harness.app, settings: EngineSettings())
        try await harness.connect(spec).value
        await end()
        #expect(harness.status(spec.id).isConnected)
        #expect(harness.server.openSessions == [2])
    }

    @Test func aLossDuringTheShutdownIsFinal() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let end = harness.pools.beginShutdown()
        harness.server.links[0].lose()
        try await harness.waitForState(.disconnected(.failed(.connectionLost)), id)
        await end()
    }

    // MARK: Idle

    private static let idleTime = Duration.seconds(1_800)

    @Test func anIdleConnectionIsDisconnectedAndComesBack() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
        try await waitUntil { harness.server.openSessions.isEmpty && harness.server.links[0].isClosed }

        // The next requests connect again, and may ask.
        harness.server.set { $0.connectSteps = [.askForPassword] }
        let requests = (0..<3).map { _ in Task { try await harness.stat(id) } }
        let question = await harness.app.nextQuestion()
        try harness.givePassword(question.id)
        for request in requests { try await request.value }
        #expect(harness.app.log.values.filter(\.isRequest).count == 1)
        #expect(
            harness.states(id) == [.connecting, .connected, .disconnected(.idle), .connecting, .connected])
    }

    /// The app has deleted it, so it must not excuse a certificate after the idle disconnect, and the next `connect`
    /// without it is the same connection.
    @Test func aStalePinIsNotUsedAgain() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.pinIsStale] }
        try await harness.connect(spec, pin: Data([1])).value
        try await harness.connect(spec).value
        #expect(harness.server.state.withLock { $0.pins } == [Data([1])])
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), spec.id)
        try await harness.stat(spec.id)
        #expect(harness.server.state.withLock { $0.pins } == [Data([1]), nil])
    }

    @Test func aRequestStartsThePeriodAnew() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: .seconds(1_000))
        try await harness.stat(id)
        // The pool has heard of its end when it answers.
        _ = try await harness.pools.fileSystem(id)
        harness.clock.advance(by: .seconds(800))
        try await harness.clock.waitForSleep(.seconds(1_000))
        #expect(harness.states(id).last == .connected)
        harness.clock.advance(by: .seconds(1_000))
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func whatIsInUseIsNotIdle() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        let request = Task { try await harness.stat(id, "hang") }
        let lease = try await harness.openTransfers(1, id)[0]
        harness.clock.advance(by: .seconds(4_000))
        try await harness.settle()
        #expect(harness.states(id) == [.connecting, .connected])
        await lease.close()
        try await harness.settle()
        #expect(!harness.clock.sleeps.contains(Self.idleTime))
        request.cancel()
        _ = await request.result
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func aChangedPeriodAppliesAtOnce() async throws {
        let harness = PoolHarness { $0.idleDisconnectSeconds = nil }
        let id = try await harness.connected()
        harness.clock.advance(by: .seconds(100_000))
        try await harness.settle()
        #expect(harness.states(id).last == .connected)
        #expect(harness.clock.sleeps.isEmpty)
        var settings = EngineSettings()
        settings.idleDisconnectSeconds = 60
        harness.pools.update(settings)
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func aTerminalKeepsTheConnection() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        let session = ObjectIdentifier(harness.key)
        harness.pools.terminalOpened(id, session: session)
        harness.pools.terminalOpened(id, session: session)
        harness.clock.advance(by: .seconds(5_000))
        harness.pools.terminalClosed(id, session: session)
        try await harness.settle()
        #expect(harness.states(id).last == .connected)
        harness.pools.terminalClosed(id, session: session)
        // The whole period again.
        try await harness.clock.waitForSleep(Self.idleTime)
        #expect(harness.states(id).last == .connected)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func theEndOfASessionEndsItsTerminals() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        let other = PoolHarness.SessionKey()
        harness.pools.begin(session: ObjectIdentifier(other), transport: AppDouble(), settings: EngineSettings())
        harness.pools.terminalOpened(id, session: ObjectIdentifier(other))
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: .seconds(5_000))
        try await harness.settle()
        #expect(harness.states(id).last == .connected)
        harness.pools.detach(session: ObjectIdentifier(other))
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func aJobWithoutASessionKeepsTheConnection() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.setJobs([.connection(id)])
        harness.clock.advance(by: .seconds(5_000))
        try await harness.settle()
        #expect(harness.states(id).last == .connected)
        harness.setJobs([])
        try await harness.clock.waitForSleep(Self.idleTime)
        #expect(harness.states(id).last == .connected)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
    }

    @Test func theJobsAreAskedAgainBeforeTheDisconnect() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        // One in an archive on the connection needs it too.
        harness.setJobsSilently([.archive(container: Location(fileSystem: .connection(id), path: .root))])
        harness.clock.advance(by: Self.idleTime)
        try await harness.settle()
        #expect(harness.states(id).last == .connected)
    }

    @Test func aJobConnectsWhatWasDisconnectedAsIdle() async throws {
        let harness = PoolHarness()
        let id = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), id)
        harness.setJobs([.connection(id)])
        try await harness.waitForState(.connected, id)
        #expect(harness.server.links.count == 2)
    }

    @Test func aCancelledConnectDoesNotEndTheAttemptOfAJob() async throws {
        let harness = PoolHarness()
        let spec = PoolHarness.spec()
        try await harness.connect(spec).value
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), spec.id)
        let gate = Gate()
        harness.server.set { $0.connectSteps = [.wait(gate)] }
        harness.setJobs([.connection(spec.id)])
        try await waitUntil { gate.waiterCount == 1 }
        let connect = harness.connect(spec)
        connect.cancel()
        await #expect(throws: VFSError.cancelled) { try await connect.value }
        gate.open()
        try await harness.waitForState(.connected, spec.id)
        #expect(harness.server.links.count == 2)
    }

    @Test func aJobDoesNotConnectWhatFailedOrWasDisconnected() async throws {
        let harness = PoolHarness()
        let requested = try await harness.connected()
        await harness.pools.disconnect(requested)()
        let failed = PoolHarness.spec()
        harness.server.set { $0.connectSteps = [.fail(wrongPassword)] }
        await #expect(throws: wrongPassword) { try await harness.connect(failed).value }
        // Idle first, and then disconnected by the user.
        let idle = try await harness.connected()
        try await harness.clock.waitForSleep(Self.idleTime)
        harness.clock.advance(by: Self.idleTime)
        try await harness.waitForState(.disconnected(.idle), idle)
        await harness.pools.disconnect(idle)()

        harness.setJobs([.connection(requested), .connection(failed.id), .connection(idle)])
        try await harness.settle()
        #expect(harness.server.links.count == 3)
        #expect(harness.states(requested).last == .disconnected(.requested))
        #expect(harness.states(failed.id).last == .disconnected(.failed(wrongPassword)))
        #expect(harness.states(idle).last == .disconnected(.requested))
    }
}
