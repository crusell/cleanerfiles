import Foundation
import VFS

/// A saved or ad-hoc connection, as it is sent to the engine (protocols.md section 2.1). It never holds a secret.
/// The fields that only the app reads are not here; `ConnectionStore` keeps them.
public struct ConnectionSpec: Codable, Sendable, Equatable {
    public var id: ConnectionID
    public var name: String
    public var `protocol`: ConnectionProtocol
    public var host: String
    /// nil means the protocol default.
    public var port: UInt16?
    public var user: String?
    public var initialPath: String?
    public var reconnectAutomatically: Bool
    /// 1 to 8.
    public var maxTransferSessions: Int
    /// Keyed by the option names of protocols.md, for example `ssh.authentication`.
    public var options: [String: String]

    public init(
        id: ConnectionID, name: String, protocol: ConnectionProtocol, host: String, port: UInt16? = nil,
        user: String? = nil, initialPath: String? = nil, reconnectAutomatically: Bool = true,
        maxTransferSessions: Int = 4, options: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.protocol = `protocol`
        self.host = host
        self.port = port
        self.user = user
        self.initialPath = initialPath
        self.reconnectAutomatically = reconnectAutomatically
        self.maxTransferSessions = maxTransferSessions
        self.options = options
    }
}

public enum ConnectionProtocol: String, Codable, Sendable, Equatable {
    case sftp, scp, ftp, ftpsExplicit, ftpsImplicit, s3, webdav
}
