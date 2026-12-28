import Foundation

/// Raise this when a message changes in a way that an older engine or app cannot read.
public let protocolVersion = 1

public typealias RequestID = UUID

public struct ProtocolVersionMismatch: Error, Equatable, Sendable {
    public var expected: Int
    public var received: Int

    public init(expected: Int, received: Int) {
        self.expected = expected
        self.received = received
    }
}

/// The envelope of everything that crosses XPC (architecture.md section 5).
///
/// The app sends `Message<RequestMessage>` and the engine answers with `Message<Reply>`. The engine sends
/// `Message<EngineMessage>`; when that holds a request, the app answers with `Message<CredentialReply>`,
/// `Message<HostKeyDecision>` or `Message<CertificateDecision>`.
///
/// On a version mismatch the receiver of a request answers with an ordinary `Message<Reply>` of its own version.
/// The sender rejects that reply with `ProtocolVersionMismatch` when it decodes it, without reading the body.
public struct Message<Body: Codable & Sendable>: Codable, Sendable {
    public let body: Body

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, body
    }

    public init(_ body: Body) {
        self.body = body
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let received = try container.decode(Int.self, forKey: .protocolVersion)
        guard received == protocolVersion else {
            throw ProtocolVersionMismatch(expected: protocolVersion, received: received)
        }
        body = try container.decode(Body.self, forKey: .body)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(protocolVersion, forKey: .protocolVersion)
        try container.encode(body, forKey: .body)
    }
}

extension Message: Equatable where Body: Equatable {}
