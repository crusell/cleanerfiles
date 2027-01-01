import EngineProtocol
import VFS

/// What a credential sheet shows. It never holds a secret.
public struct CredentialQuestion: Sendable, Equatable {
    public enum Note: Sendable, Equatable {
        /// The same secret was asked for before in this attempt.
        case rejected
        /// A secret is stored, but for another address or user.
        case endpointChanged
    }

    public let request: CredentialRequest
    public let connection: ConnectionSpec
    /// The key file of a passphrase, from the prompt of ssh.
    public let keyPath: String?
    public let offersRemember: Bool
    public let note: Note?

    public init(
        request: CredentialRequest, connection: ConnectionSpec, keyPath: String?, offersRemember: Bool, note: Note?
    ) {
        self.request = request
        self.connection = connection
        self.keyPath = keyPath
        self.offersRemember = offersRemember
        self.note = note
    }
}
