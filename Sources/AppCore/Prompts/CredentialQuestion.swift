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
    public let offersRemember: Bool
    public let note: Note?

    /// The sheet for the secret key of S3 asks for the session token too, which is never stored (security.md section 9).
    public var asksSessionToken: Bool {
        request.kind == .s3SecretKey && connection.options.s3?.useSessionToken == true
    }

    public init(
        request: CredentialRequest, connection: ConnectionSpec, offersRemember: Bool, note: Note?
    ) {
        self.request = request
        self.connection = connection
        self.offersRemember = offersRemember
        self.note = note
    }
}
