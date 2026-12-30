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
    public enum Kind: Codable, Sendable, Equatable {
        /// `text` is what the session said.
        case text
        /// The connection stands, but a key that the user trusts could not be saved. `text` is empty, because the
        /// engine writes none for the user.
        case hostKeyNotSaved(host: String, port: UInt16)
    }

    public var connection: ConnectionID
    public var kind: Kind
    public var text: String

    public init(connection: ConnectionID, kind: Kind = .text, text: String = "") {
        self.connection = connection
        self.kind = kind
        self.text = text
    }
}
