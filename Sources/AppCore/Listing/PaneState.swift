import EngineProtocol
import VFS

/// What a pane shows (ui.md section 2.2, design-spec.md section 9.2).
public enum PaneState: Equatable, Sendable {
    case notConnected, connecting, loading
    case loadingMore(count: Int)  // content, with "Loading… N items so far"
    case content, refreshing, emptyFolder, noResults, accessNeeded
    case error(VFSError)
    case reconnecting(attempt: Int?)  // nil after an engine crash
    case waitingForService, offline, disconnected
}

/// Everything the designed state depends on.
public struct PaneCondition: Sendable {
    public var listing: ListingState
    public var isRefreshing = false
    public var fileSystem: FileSystemID
    public var connection: ConnectionState?  // nil: no session
    public var entryCount = 0  // all entries
    public var visibleCount = 0  // rows after hidden files and filter
    public var hasFilter = false
    public var isSearch = false  // the rows are what a search has found
    public var isPrivacyDenial = false  // LocalFS says macOS privacy protection blocks the folder
    public var isWaitingForService = false  // no answer from the engine for 1 s

    public init(listing: ListingState, fileSystem: FileSystemID) {
        self.listing = listing
        self.fileSystem = fileSystem
    }

    public var paneState: PaneState {
        if isWaitingForService {
            return .waitingForService
        }
        switch listing {
        case .idle:
            if case .connection = fileSystem {
                switch connection {
                case nil, .disconnected: return .notConnected
                case .connecting, .connected, .reconnecting: break
                }
            }
            return .loading
        case .loading:
            if case .connection = fileSystem, connection != .connected {
                return .connecting
            }
            return .loading
        case .partial(let count):
            return .loadingMore(count: count)
        case .loaded:
            if isRefreshing {
                return .refreshing
            }
            if visibleCount > 0 {
                return .content
            }
            // A folder with only hidden files is an empty folder.
            return isSearch || (hasFilter && entryCount > 0) ? .noResults : .emptyFolder
        case .error(let error):
            if case .permissionDenied = error, isPrivacyDenial, fileSystem == .local {
                return .accessNeeded
            }
            return .error(error)
        case .disconnected(let listingReason):
            switch connection {
            case .reconnecting(let attempt): return .reconnecting(attempt: attempt)
            case .connecting: return .connecting
            case .disconnected(let reason): return Self.state(after: reason)
            case .connected, nil: return Self.state(after: listingReason)
            }
        }
    }

    private static func state(after reason: DisconnectReason) -> PaneState {
        switch reason {
        case .engineRestarted: .reconnecting(attempt: nil)
        case .failed(.connectionLost), .failed(.timedOut), .failed(.serverBusy), .failed(.hostNotFound),
            .failed(.connectionRefused):
            .offline
        case .failed(let error): .error(error)
        case .requested, .idle: .disconnected
        }
    }
}
