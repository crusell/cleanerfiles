import Diagnostics
import Foundation
import VFS

public struct HTTPRequest: Sendable {
    public enum Body: Sendable {
        case data(Data)
        /// Read once and closed at the end. Without a `length` the body is sent in chunks. With one, a source that has
        /// more or less fails the request. A challenge to it is not asked about, because it cannot be sent again: the
        /// caller gets the `401`, and another request has to answer the challenge first.
        case stream(any ByteSource, length: UInt64?)
    }

    public var method: String
    /// Sent as it is. Make it from an encoded path with `URL(string:encodingInvalidCharacters:)` and `false`.
    public var url: URL
    public var headers: [String: String]
    public var body: Body?
    /// Even then a redirect is followed only to the same scheme, host and port, with the same method and without a
    /// streamed body. The response to any other request is the redirect itself.
    public var followsRedirects = true
    /// From the last byte of the body to the response. The time in which a hook is asked does not count.
    public var replyTimeout: Duration = .seconds(30)
    /// How long no byte may move, in either direction.
    public var dataStall: Duration = .seconds(60)
    /// For a `GET` with a large body. It changes something on Linux only, where a slow reader cannot hold the server
    /// back: the body is fetched in ranges.
    public var isDownload = false

    public init(_ method: String, _ url: URL, headers: [String: String] = [:], body: Body? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public let status: Int
    /// Where the response came from, which is another place than asked after a redirect.
    public let url: URL
    /// The body, without its content coding if `URLSession` knows it. Read it to the end or close it, or the
    /// connection stays in use.
    public let body: any ByteSource
    package let headers: [String: String]  // names in lower case

    init(status: Int, url: URL, headers: [String: String], body: any ByteSource) {
        self.status = status
        self.url = url
        self.headers = Dictionary(headers.map { ($0.lowercased(), $1) }, uniquingKeysWith: { first, _ in first })
        self.body = body
    }

    /// The value of a header, in any spelling of the name.
    public subscript(_ name: String) -> String? { headers[name.lowercased()] }
}

/// A question of the server or a proxy for a name and a password.
public struct HTTPChallenge: Sendable, Equatable {
    public enum Method: Sendable, Equatable { case basic, digest, ntlm, negotiate }

    public let method: Method
    public let realm: String?
    /// How often the answer to this request was refused before.
    public let previousFailures: Int
}

public enum HTTPChallengeAnswer: Sendable {
    /// Kept in memory for the later requests of the same transport.
    case credential(user: String, password: Secret)
    /// The next method that the server offers is tried.
    case otherMethod
    /// The caller gets the `401`, on macOS without its body.
    case none
}

/// What a server shows to prove its identity.
public struct HTTPServerIdentity: Sendable {
    public let host: String
    public let port: Int
    /// The certificates in DER form as the server sent them, its own first.
    public let certificates: [Data]

    package init(host: String, port: Int, certificates: [Data]) {
        self.host = host
        self.port = port
        self.certificates = certificates
    }
}
