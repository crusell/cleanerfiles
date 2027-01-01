import AppCore
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

private let remote = FileSystemID.connection(ConnectionID())

private func state(
    _ listing: ListingState, on fileSystem: FileSystemID = .local,
    _ change: (inout PaneCondition) -> Void = { _ in }
) -> PaneState {
    var condition = PaneCondition(listing: listing, fileSystem: fileSystem)
    change(&condition)
    return condition.paneState
}

/// A pane on a connection, whose state changes only by what the engine reports.
@MainActor private final class RemotePane {
    let id = ConnectionID()
    private let connections = ConnectionStates()
    private let listing = ListingModel()
    private let router: EngineEventRouter

    init() {
        let fileSystem = FileSystemID.connection(id)
        router = EngineEventRouter(connections: connections) { [listing] in [(fileSystem, listing)] }
    }

    var shown: PaneState {
        PaneCondition(listing: listing, fileSystem: .connection(id), connections: connections).paneState
    }

    /// The app has sent `connect`.
    func connect() { connections.add(id) }

    /// Shows the root, which has one folder.
    func load() async throws {
        let fileSystem = InMemoryFileSystem(id: .connection(id))
        try await fileSystem.createDirectory(VFSPath.root.appending("folder"))
        listing.list(.root, on: fileSystem)
        try await waitUntil { [listing] in await listing.state == .loaded }
    }

    func report(_ states: [ConnectionState]) {
        for state in states {
            router.receive(.event(.connectionStateChanged(ConnectionStateChange(connection: id, state: state))))
        }
    }

    func report(_ status: EngineStatus) { router.receive(.status(status)) }
}

/// What the engine reports after `connected`, and what the pane then shows.
struct RemoteScript: Sendable, CustomTestStringConvertible {
    let states: [ConnectionState]
    let shown: PaneState

    init(_ states: ConnectionState..., shows shown: PaneState) {
        self.states = states
        self.shown = shown
    }

    var testDescription: String { "\(states) shows \(shown)" }
}

/// The designed-state table of ui.md section 2.2: the first 14 tests are its rows, in order.
@Suite(.tags(.unit, .app))
struct Unit_App_PaneState {
    @Test("Not connected: idle and no session", arguments: [nil, ConnectionState.disconnected(.requested)])
    func notConnected(connection: ConnectionState?) {
        #expect(state(.idle, on: remote) { $0.connection = connection } == .notConnected)
    }

    @Test("Connecting: loading and the connection is connecting")
    func connecting() {
        #expect(state(.loading, on: remote) { $0.connection = .connecting } == .connecting)
    }

    @Test("Loading: loading and connected, or local")
    func loading() {
        #expect(state(.loading, on: remote) { $0.connection = .connected } == .loading)
        #expect(state(.loading) == .loading)
    }

    @Test("Content with the item count: a partial listing")
    func loadingMore() {
        let shown = state(.partial(count: 40)) {
            $0.entryCount = 40
            $0.visibleCount = 30
        }
        #expect(shown == .loadingMore(count: 40))
    }

    @Test("Content: loaded with visible entries")
    func content() {
        let shown = state(.loaded) {
            $0.entryCount = 3
            $0.visibleCount = 2
        }
        #expect(shown == .content)
    }

    @Test("Refreshing: loaded and refreshing")
    func refreshing() {
        let shown = state(.loaded) {
            $0.isRefreshing = true
            $0.entryCount = 3
            $0.visibleCount = 3
        }
        #expect(shown == .refreshing)
    }

    @Test("Empty folder: loaded with no entries and no filter")
    func emptyFolder() {
        #expect(state(.loaded) == .emptyFolder)
    }

    @Test("No results: loaded, entries exist and the filter matches none")
    func noResults() {
        let shown = state(.loaded) {
            $0.entryCount = 3
            $0.hasFilter = true
        }
        #expect(shown == .noResults)
    }

    @Test("Access needed: permission denied by macOS privacy protection on a local folder")
    func accessNeeded() {
        #expect(state(.error(.permissionDenied(.root))) { $0.isPrivacyDenial = true } == .accessNeeded)
    }

    @Test("Error: any other listing error", arguments: [VFSError.notFound(.root), .timedOut, .connectionLost])
    func error(failure: VFSError) {
        #expect(state(.error(failure)) == .error(failure))
    }

    @Test("Reconnecting: disconnected while the pool reconnects")
    func reconnecting() {
        let shown = state(.disconnected(.failed(.connectionLost)), on: remote) {
            $0.connection = .reconnecting(attempt: 2)
        }
        #expect(shown == .reconnecting(attempt: 2))
    }

    @Test(
        "Waiting for the background service: no answer from the engine, whatever the listing says",
        arguments: [ListingState.idle, .loading, .loaded, .error(.timedOut), .disconnected(.engineRestarted)])
    func waitingForService(listing: ListingState) {
        #expect(state(listing, on: remote) { $0.isWaitingForService = true } == .waitingForService)
    }

    @Test("Offline: disconnected by a lost connection or an unreachable network")
    func offline() {
        let shown = state(.disconnected(.requested), on: remote) {
            $0.connection = .disconnected(.failed(.connectionLost))
        }
        #expect(shown == .offline)
        for error in [VFSError.hostNotFound("example.test"), .connectionRefused, .timedOut, .serverBusy()] {
            #expect(state(.disconnected(.failed(error)), on: remote) == .offline)
        }
    }

    @Test(
        "Disconnected: by the user or the idle timeout",
        arguments: [DisconnectReason.requested, .idle])
    func disconnected(reason: DisconnectReason) {
        let shown = state(.disconnected(.failed(.connectionLost)), on: remote) {
            $0.connection = .disconnected(reason)
        }
        #expect(shown == .disconnected)
        #expect(state(.disconnected(reason), on: remote) == .disconnected)
    }

    @Test("Idle with a session, or on a local folder, is about to load")
    func idleWithSession() {
        #expect(state(.idle) == .loading)
        #expect(state(.idle, on: remote) { $0.connection = .connected } == .loading)
    }

    @Test("Permission denied without a local privacy denial is an error")
    func permissionDeniedIsError() {
        let denied = VFSError.permissionDenied(.root)
        #expect(state(.error(denied)) == .error(denied))
        #expect(state(.error(denied), on: remote) { $0.isPrivacyDenial = true } == .error(denied))
    }

    @Test("An engine crash shows reconnecting with no attempt number")
    func engineRestarted() {
        #expect(state(.disconnected(.engineRestarted), on: remote) == .reconnecting(attempt: nil))
        let shown = state(.disconnected(.requested), on: remote) {
            $0.connection = .disconnected(.engineRestarted)
        }
        #expect(shown == .reconnecting(attempt: nil))
    }

    @Test(
        "A connection that the server or the user refused is an error, not Offline",
        arguments: [
            VFSError.authenticationFailed(reason: ""), .hostKeyRejected, .certificateRejected(reason: ""),
            .protocolViolation(detail: ""),
        ])
    func refusedConnection(error: VFSError) {
        #expect(state(.disconnected(.failed(error)), on: remote) == .error(error))
        let shown = state(.disconnected(.failed(.connectionLost)), on: remote) {
            $0.connection = .disconnected(.failed(error))
        }
        #expect(shown == .error(error))
    }

    @Test("A disconnected listing whose connection is connecting again shows connecting")
    func connectingAgain() {
        #expect(state(.disconnected(.idle), on: remote) { $0.connection = .connecting } == .connecting)
    }

    @Test("A folder with only hidden files is an empty folder")
    func onlyHiddenFiles() {
        #expect(state(.loaded) { $0.entryCount = 2 } == .emptyFolder)
    }

    // MARK: - The state of the connection

    @Test(
        "What each state of a connection is called",
        arguments: [
            (ConnectionState.connecting, PaneState.connecting), (.connected, nil),
            (.reconnecting(attempt: 3), .reconnecting(attempt: 3)),
            (.disconnected(.requested), .disconnected), (.disconnected(.idle), .disconnected),
            (.disconnected(.engineRestarted), .reconnecting(attempt: nil)),
            (.disconnected(.failed(.cancelled)), .disconnected),
            (.disconnected(.failed(.connectionLost)), .offline), (.disconnected(.failed(.timedOut)), .offline),
            (.disconnected(.failed(.serverBusy())), .offline),
            (.disconnected(.failed(.hostNotFound("example.test"))), .offline),
            (.disconnected(.failed(.connectionRefused)), .offline),
            // Also what Cancel in the host-key sheet ends with.
            (.disconnected(.failed(.hostKeyRejected)), .error(.hostKeyRejected)),
            (
                .disconnected(.failed(.certificateRejected(reason: "expired"))),
                .error(.certificateRejected(reason: "expired"))
            ),
            (
                .disconnected(.failed(.authenticationFailed(reason: "no"))),
                .error(.authenticationFailed(reason: "no"))
            ),
            (
                .disconnected(.failed(.unsupported(operation: "connect"))),
                .error(.unsupported(operation: "connect"))
            ),
        ] as [(ConnectionState, PaneState?)])
    func connectionState(_ connection: ConnectionState, shown: PaneState?) {
        #expect(connection.paneState == shown)
    }

    // MARK: - Remote rows, from the events of the engine

    @Test(
        "A loaded remote folder follows its connection",
        arguments: [
            RemoteScript(shows: .content),
            RemoteScript(.reconnecting(attempt: 1), shows: .reconnecting(attempt: 1)),
            RemoteScript(.reconnecting(attempt: 1), .reconnecting(attempt: 2), shows: .reconnecting(attempt: 2)),
            RemoteScript(.reconnecting(attempt: 1), .connecting, shows: .connecting),
            RemoteScript(.reconnecting(attempt: 5), .disconnected(.failed(.connectionLost)), shows: .offline),
            RemoteScript(.disconnected(.failed(.hostNotFound("example.test"))), shows: .offline),
            RemoteScript(.disconnected(.requested), shows: .disconnected),
            RemoteScript(.disconnected(.idle), shows: .disconnected),
            RemoteScript(.disconnected(.idle), .connecting, shows: .connecting),
            RemoteScript(
                .disconnected(.idle), .connecting, .disconnected(.failed(.cancelled)), shows: .disconnected),
            RemoteScript(
                .disconnected(.idle), .connecting, .disconnected(.failed(.hostKeyRejected)),
                shows: .error(.hostKeyRejected)),
        ])
    @MainActor func loadedFolder(_ script: RemoteScript) async throws {
        let pane = RemotePane()
        pane.connect()
        pane.report([.connected])
        try await pane.load()
        pane.report(script.states)
        #expect(pane.shown == script.shown)
    }

    @Test(
        "A remote folder that was never listed follows its connection",
        arguments: [
            RemoteScript(shows: .connecting),
            RemoteScript(.connecting, shows: .connecting),
            RemoteScript(.connecting, .connected, shows: .loading),
            RemoteScript(.connected, .reconnecting(attempt: 2), shows: .reconnecting(attempt: 2)),
            RemoteScript(.connected, .disconnected(.requested), shows: .notConnected),
            RemoteScript(.connected, .disconnected(.idle), shows: .notConnected),
            RemoteScript(.connecting, .disconnected(.failed(.timedOut)), shows: .offline),
            RemoteScript(.connecting, .disconnected(.failed(.cancelled)), shows: .disconnected),
            RemoteScript(
                .connecting, .disconnected(.failed(.authenticationFailed(reason: "no"))),
                shows: .error(.authenticationFailed(reason: "no"))),
        ])
    @MainActor func idleFolder(_ script: RemoteScript) {
        let pane = RemotePane()
        pane.report(script.states)
        #expect(pane.shown == .notConnected, "Nobody has connected it")
        pane.connect()
        pane.report(script.states)
        #expect(pane.shown == script.shown)
    }

    @Test("A crash of the engine shows Reconnecting, and the next connect shows Connecting", arguments: [true, false])
    @MainActor func crash(isLoaded: Bool) async throws {
        let pane = RemotePane()
        pane.connect()
        pane.report([.connected])
        if isLoaded { try await pane.load() }
        pane.report(.interrupted)
        #expect(pane.shown == .reconnecting(attempt: nil))
        pane.report(.starting)
        #expect(pane.shown == .reconnecting(attempt: nil))
        pane.connect()
        #expect(pane.shown == .connecting)
    }
}
