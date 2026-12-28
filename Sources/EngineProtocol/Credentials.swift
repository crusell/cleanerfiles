import Diagnostics
import Foundation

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
