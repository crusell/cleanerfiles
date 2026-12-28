import Diagnostics
import Foundation
import VFS

/// The secrets the engine can ask the app for (protocols.md section 2.2).
public enum CredentialKind: String, Codable, Sendable, Equatable, CaseIterable {
    case password
    case keyPassphrase
    case oneTimeCode
    case s3SecretKey
    case archivePassword
}

/// The engine-initiated request `needCredential`.
public struct CredentialRequest: Codable, Sendable, Equatable {
    public var kind: CredentialKind
    public var connection: ConnectionID
    public var prompt: String

    public init(kind: CredentialKind, connection: ConnectionID, prompt: String) {
        self.kind = kind
        self.connection = connection
        self.prompt = prompt
    }
}

/// The app's answer to `needCredential`. This is the only type in the module that can carry a `Secret`
/// (security.md section 11.2). Coding goes through temporary `Data` copies, which cannot be cleared
/// (security.md section 5.5).
public enum CredentialReply: Codable, Sendable {
    case secret(Secret)
    case cancelled

    private enum CodingKeys: String, CodingKey {
        case secret
    }

    /// A reply without the key is `cancelled`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let bytes = try container.decodeIfPresent(Data.self, forKey: .secret) {
            self = .secret(Secret(bytes: bytes))
        } else {
            self = .cancelled
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if case .secret(let secret) = self {
            try container.encode(secret.withUnsafeBytes { Data($0) }, forKey: .secret)
        }
    }
}
