import EngineProtocol
import VFS

/// Where a tab's listing is (ui.md section 2.2).
public enum ListingState: Equatable, Sendable {
    case idle, loading
    case partial(count: Int)  // entries read so far, hidden ones included
    case loaded
    case error(VFSError)
    case disconnected(DisconnectReason)
}
