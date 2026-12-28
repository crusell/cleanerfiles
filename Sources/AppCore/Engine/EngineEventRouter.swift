import Diagnostics
import EngineClient
import EngineProtocol
import VFS

/// A model that owns the state behind some of the engine's events.
@MainActor
public protocol EngineEventReceiver: AnyObject {
    func receive(_ event: EngineEvent)
}

@MainActor
public protocol JobEventReceiver: EngineEventReceiver {
    /// Events for any other job are dropped.
    func hasJob(_ id: JobID) -> Bool
}

/// Takes everything that `EngineClient` reports and gives each event to the one model that owns that state (ui.md
/// section 1.4). An event whose model is not there is dropped.
@MainActor
public final class EngineEventRouter {
    public let connections: ConnectionStates

    /// `jobProgress`, `jobStateChanged`, `conflictRaised` and `queueProblem`.
    public weak var jobs: (any JobEventReceiver)?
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

    /// Returns when the client is closed or the task is cancelled.
    public func run(_ updates: AsyncStream<EngineUpdate>) async {
        for await update in updates { receive(update) }
    }

    public func receive(_ update: EngineUpdate) {
        switch update {
        case .event(let event): route(event)
        case .status(let status):
            connections.engineChanged(to: status)
            switch status {
            case .interrupted, .stopped: engineHasGone()
            case .idle, .starting, .waiting, .running: break
            }
        }
    }

    /// Every session of the engine has gone with it. A folder of the Mac needs none.
    private func engineHasGone() {
        let state = ConnectionState.disconnected(.engineRestarted)
        for connection in connections.states.keys { _ = connections.change(connection, to: state) }
        for (fileSystem, listing) in listings() where fileSystem != .local {
            listing.connectionStateChanged(state)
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
        case .jobProgress(let progress): route(event, ofJob: progress.jobID, "jobProgress")
        case .jobStateChanged(let change): route(event, ofJob: change.jobID, "jobStateChanged")
        case .conflictRaised(let conflict): route(event, ofJob: conflict.jobID, "conflictRaised")
        case .queueProblem: route(event, to: jobs, "queueProblem")
        case .requestCancelled: route(event, to: prompts, "requestCancelled")
        case .logLine: activityLog?.receive(event)  // logging a dropped line could make another one
        case .measureTreeProgress: route(event, to: folderSizes, "measureTreeProgress")
        case .syncCompareProgress: route(event, to: sync, "syncCompareProgress")
        case .certificatePinIsStale: route(event, to: certificatePins, "certificatePinIsStale")
        case .listingBatch: drop("listingBatch")  // `EngineClient` keeps these
        case .unknown(let name): log.warning("Dropped an unknown event of the engine: \(.public(name))")
        }
    }

    private func route(_ event: EngineEvent, to receiver: (any EngineEventReceiver)?, _ name: String) {
        if let receiver { receiver.receive(event) } else { drop(name) }
    }

    private func route(_ event: EngineEvent, ofJob id: JobID, _ name: String) {
        if let jobs, jobs.hasJob(id) { jobs.receive(event) } else { drop(name) }
    }

    private func drop(_ name: String) {
        log.debug("Dropped the event \(.public(name)), which belongs to no open model")
    }
}

extension FileSystemID {
    /// The connection this file system needs. An archive needs the one that its file is on.
    fileprivate var connection: ConnectionID? {
        switch self {
        case .local: nil
        case .connection(let id): id
        case .archive(let container): container.fileSystem.connection
        }
    }
}
