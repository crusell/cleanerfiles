import AppCore
import EngineProtocol
import Foundation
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
}
