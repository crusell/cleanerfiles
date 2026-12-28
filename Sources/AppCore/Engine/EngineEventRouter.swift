import Diagnostics
import EngineClient
import EngineProtocol
import VFS

/// A model that owns the state behind some of the engine's events.
@MainActor
public protocol EngineEventReceiver: AnyObject {
    /// False when the event is about something that the model does not know, such as another job. It is then dropped.
    func receive(_ event: EngineEvent) -> Bool
}

/// Takes everything that `EngineClient` reports and gives each event to the one model that owns that state (ui.md
/// section 1.4). An event whose model is not there is dropped.
@MainActor
public final class EngineEventRouter {
    public let connections: ConnectionStates

    /// `jobProgress`, `jobStateChanged`, `conflictRaised` and `queueProblem`.
    public weak var jobs: (any EngineEventReceiver)?
    /// `requestCancelled`.
    public weak var prompts: (any EngineEventReceiver)?
    /// `logLine`.
    public weak var activityLog: (any EngineEventReceiver)?
    /// `measureTreeProgress`.
    public weak var folderSizes: (any EngineEventReceiver)?
    /// `syncCompareProgress`.
    public weak var sync: (any EngineEventReceiver)?
    /// `certificatePinIsStale`.
    public weak var certificatePins: (any EngineEventReceiver)?

    /// For tests.
    package var log = Log(.appCore)

    private let listings: () -> [(fileSystem: FileSystemID, listing: ListingModel)]

    /// `listings` gives the listing of every tab that is open now, with the file system of its folder.
    public init(
        connections: ConnectionStates, listings: @escaping () -> [(fileSystem: FileSystemID, listing: ListingModel)]
    ) {
        self.connections = connections
        self.listings = listings
    }

    /// For every element of `EngineClient.updates`, in order.
    public func receive(_ update: EngineUpdate) {
        switch update {
        case .event(let event): route(event)
        case .status(let status):
            connections.engineChanged(to: status)
            switch status {
            case .interrupted, .stopped: engineHasGone()
            case .running: relistWithoutConnection()
            case .idle, .starting, .waiting: break
            }
        }
    }

    /// Every session of the engine has gone with it. A connection that was disconnected before keeps its reason. What is
    /// on the Mac has no session: its rows stay, and only a listing that is under way fails. It is told here, because the
    /// engine can be back before the listing hears of the failure from its reader, and then nothing would start it again.
    private func engineHasGone() {
        let state = ConnectionState.disconnected(.engineRestarted)
        let lost = connections.states.filter { !$0.value.isDisconnected }.keys
        for connection in lost { _ = connections.change(connection, to: state) }
        for (fileSystem, listing) in listings() {
            if let connection = fileSystem.connection {
                if lost.contains(connection) { listing.connectionStateChanged(state) }
            } else if listing.state != .loaded || listing.isRefreshing {
                listing.connectionStateChanged(.disconnected(.failed(.connectionLost)))
            }
        }
    }

    /// No connection reports the return of the engine to a listing on the Mac that failed with it.
    private func relistWithoutConnection() {
        for (fileSystem, listing) in listings() where fileSystem.connection == nil {
            if case .disconnected = listing.state { listing.reload() }
        }
    }

    // No `default`, so that a new event must be handled here.
    private func route(_ event: EngineEvent) {
        switch event {
        case .connectionStateChanged(let change):
            guard connections.change(change.connection, to: change.state) else { return drop("connectionStateChanged") }
            for (fileSystem, listing) in listings() where fileSystem.connection == change.connection {
                listing.connectionStateChanged(change.state)
            }
        case .connectionNotice(let notice):
            if !connections.show(notice) { drop("connectionNotice") }
        case .jobProgress: route(event, to: jobs, "jobProgress")
        case .jobStateChanged: route(event, to: jobs, "jobStateChanged")
        case .conflictRaised: route(event, to: jobs, "conflictRaised")
        case .queueProblem: route(event, to: jobs, "queueProblem")
        case .requestCancelled: route(event, to: prompts, "requestCancelled")
        case .logLine: _ = activityLog?.receive(event)  // logging a dropped line could make another one
        case .measureTreeProgress: route(event, to: folderSizes, "measureTreeProgress")
        case .syncCompareProgress: route(event, to: sync, "syncCompareProgress")
        case .certificatePinIsStale: route(event, to: certificatePins, "certificatePinIsStale")
        case .listingBatch: drop("listingBatch")  // `EngineClient` keeps these
        case .unknown(let name): log.warning("Dropped an unknown event of the engine: \(.public(name))")
        }
    }

    private func route(_ event: EngineEvent, to receiver: (any EngineEventReceiver)?, _ name: String) {
        if receiver?.receive(event) != true { drop(name) }
    }

    private func drop(_ name: String) {
        log.debug("Dropped the event \(.public(name)), which belongs to no open model")
    }
}

extension ConnectionState {
    fileprivate var isDisconnected: Bool {
        if case .disconnected = self { true } else { false }
    }
}

extension FileSystemID {
    /// The connection this file system needs. An archive needs the one that its file is on.
    var connection: ConnectionID? {
        switch self {
        case .local: nil
        case .connection(let id): id
        case .archive(let container): container.fileSystem.connection
        }
    }
}
