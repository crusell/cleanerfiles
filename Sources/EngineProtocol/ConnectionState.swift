import VFS

/// The one state per connection that the UI sees (architecture.md section 6).
public enum ConnectionState: Codable, Sendable, Equatable {
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected(DisconnectReason)
}

public enum DisconnectReason: Codable, Sendable, Equatable {
    case requested
    case idle
    case engineRestarted
    case failed(VFSError)
}

public struct ConnectionStateChange: Codable, Sendable, Equatable {
    public var connection: ConnectionID
    public var state: ConnectionState

    public init(connection: ConnectionID, state: ConnectionState) {
        self.connection = connection
        self.state = state
    }
}

/// Informational text from a session that needs no reply, for example "Touch your security key".
public struct ConnectionNotice: Codable, Sendable, Equatable {
    public var connection: ConnectionID
    public var text: String

    public init(connection: ConnectionID, text: String) {
        self.connection = connection
        self.text = text
    }
}
