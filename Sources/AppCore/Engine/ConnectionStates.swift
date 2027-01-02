import EngineClient
import EngineProtocol
import Observation
import VFS

/// The state of the engine and of every open connection, for the panes (architecture.md section 6).
@MainActor @Observable
public final class ConnectionStates {
    public private(set) var engine = EngineStatus.idle
    /// Only connections that were added.
    public private(set) var states: [ConnectionID: ConnectionState] = [:]
    /// The latest `connectionNotice`, until the state of its connection changes.
    public private(set) var notices: [ConnectionID: ConnectionNotice] = [:]

    /// Called after each state that the engine reports, also when it is the same again, and when the engine has gone. Not
    /// for `add`.
    @ObservationIgnored
    var onStateChange: ((_ connection: ConnectionID, _ old: ConnectionState, _ new: ConnectionState) -> Void)?
    /// Called when a connection was `connected` and is not any more, after `onStateChange`.
    @ObservationIgnored var onLoss: ((ConnectionID) -> Void)?
    @ObservationIgnored var onEngineChange: ((EngineStatus) -> Void)?
    /// Called when the session with the engine was given up for a new one. The connections still stand.
    @ObservationIgnored var onRenewal: (() -> Void)?

    /// "Waiting for the background service".
    public var isWaitingForService: Bool { engine == .waiting }

    public init() {}

    /// Whether the engine can use this file system now. One that needs no connection always counts.
    func isConnected(_ fileSystem: FileSystemID) -> Bool {
        fileSystem.connectionID.map { states[$0] == .connected } ?? true
    }

    /// Call it before `connect` is sent, because the engine's events for an unknown connection are dropped.
    public func add(_ connection: ConnectionID) {
        states[connection] = .connecting
        notices[connection] = nil
    }

    public func remove(_ connection: ConnectionID) {
        states[connection] = nil
        notices[connection] = nil
    }

    func engineChanged(to status: EngineStatus) {
        engine = status
        onEngineChange?(status)
        if status == .idle { onRenewal?() }
    }

    /// False when the connection is not known.
    func change(_ connection: ConnectionID, to state: ConnectionState) -> Bool {
        guard let old = states[connection] else { return false }
        states[connection] = state
        if state != old { notices[connection] = nil }
        onStateChange?(connection, old, state)
        if old == .connected, state != .connected { onLoss?(connection) }
        return true
    }

    /// False when the connection is not known.
    func show(_ notice: ConnectionNotice) -> Bool {
        guard states[notice.connection] != nil else { return false }
        notices[notice.connection] = notice
        return true
    }
}

extension PaneCondition {
    /// What the listing and the engine say. The filter and the denial by macOS are for the caller to add.
    @MainActor
    public init(listing: ListingModel, fileSystem: FileSystemID, connections: ConnectionStates) {
        self.init(listing: listing.state, fileSystem: fileSystem)
        isRefreshing = listing.isRefreshing
        connection = fileSystem.connectionID.flatMap { connections.states[$0] }
        entryCount = listing.entries.count
        visibleCount = listing.order.count
        isWaitingForService = connections.isWaitingForService
    }
}
