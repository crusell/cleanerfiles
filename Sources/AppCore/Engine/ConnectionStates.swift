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
    public private(set) var notices: [ConnectionID: String] = [:]

    /// "Waiting for the background service".
    public var isWaitingForService: Bool { engine == .waiting }

    public init() {}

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
    }

    /// False when the connection is not known.
    func change(_ connection: ConnectionID, to state: ConnectionState) -> Bool {
        guard states[connection] != nil else { return false }
        states[connection] = state
        notices[connection] = nil
        return true
    }

    /// False when the connection is not known.
    func show(_ notice: ConnectionNotice) -> Bool {
        guard states[notice.connection] != nil else { return false }
        notices[notice.connection] = notice.text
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
