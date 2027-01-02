import Foundation

/// A saved or ad-hoc connection (protocols.md section 2.1). It has no field for a secret: passwords, passphrases
/// and keys belong to the Keychain.
public struct ConnectionSpec: Identifiable, Hashable, Codable, Sendable {
    package static let transferSessionRange = 1...8

    public private(set) var id: ConnectionID
    public var name: String
    public var `protocol`: ConnectionProtocol
    public var host: String
    /// nil means the protocol's default.
    public var port: UInt16?
    public var user: String?
    public var initialPath: String?
    public var reconnectAutomatically: Bool
    public var maxTransferSessions: Int
    public var options: ConnectionOptions

    // Only the app reads the fields below.
    public var groupID: UUID?
    /// Position inside the group; the library assigns it.
    public var sortIndex: Int
    public var isFavourite: Bool
    public var localFolder: String?
    public var syncWithICloud: Bool

    /// `name` defaults to `host`.
    public init(id: ConnectionID = ConnectionID(), name: String? = nil, protocol: ConnectionProtocol, host: String) {
        self.id = id
        self.name = name ?? host
        self.protocol = `protocol`
        self.host = host
        reconnectAutomatically = true
        maxTransferSessions = 4
        options = .defaults(for: `protocol`)
        sortIndex = 0
        isFavourite = false
        syncWithICloud = false
    }

    /// Everything travels in clear text (security.md 7.4).
    public var isUnencrypted: Bool { `protocol` == .ftp || addressURL?.scheme?.lowercased() == "http" }

    /// What S3 and WebDAV connect to, as typed: the effective endpoint or the URL. nil for the other protocols.
    public var addressText: String? {
        switch options {
        case .s3(let s3): s3.effectiveEndpoint
        case .webdav(let webdav): webdav.url
        case .sftp, .scp, .smb, .ftp: nil
        }
    }

    /// `addressText` as a URL; nil also for text that is no URL.
    public var addressURL: URL? { addressText.flatMap { URL(string: $0) } }

    /// The host of `addressURL` as it goes over the network: an international name in its ASCII form (`xn--`), an IPv6
    /// address without brackets. nil without one.
    public var addressHost: String? {
        guard let text = addressText, let host = URLComponents(string: text)?.encodedHost, !host.isEmpty else {
            return nil
        }
        return host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
    }

    /// The host and port that the connection talks to: for S3 and WebDAV `addressHost` and the port of `addressURL`,
    /// or the default port of its scheme.
    public var endpoint: (host: String, port: UInt16?) {
        guard let url = addressURL, let urlHost = addressHost else { return (host, port) }
        let port = url.port.flatMap(UInt16.init(exactly:)) ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        return (urlHost, port)
    }

    /// The same, and a secret is used over it: false for an anonymous login. S3 signs with its secret key and does not
    /// send it, but its requests can be repeated, so it is warned about as well (security.md section 7.4).
    public var sendsPasswordUnencrypted: Bool { isUnencrypted && options.ftp?.anonymous != true }

    /// A copy with another identity, every other field equal.
    public func withID(_ id: ConnectionID) -> ConnectionSpec {
        var copy = self
        copy.id = id
        return copy
    }

    /// The folder of `initialPath`, or the root if there is none.
    package var initialFolder: VFSPath {
        get throws {
            let names = (initialPath ?? "").utf8.split(separator: UInt8(ascii: "/"))
            return try VFSPath(components: names.map { FileName(raw: Data($0)) })
        }
    }

    /// `localFolder`, `ssh.privateKeyPath` and `ssh.agentSocketPath` in `~` form when inside `home`.
    public func abbreviatingHome(_ home: String) -> ConnectionSpec {
        let home = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard !home.isEmpty else { return self }
        func abbreviate(_ path: String) -> String {
            path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        }
        func abbreviate(_ ssh: SSHOptions) -> SSHOptions {
            var ssh = ssh
            ssh.privateKeyPath = ssh.privateKeyPath.map(abbreviate)
            ssh.agentSocketPath = abbreviate(ssh.agentSocketPath)
            return ssh
        }
        var copy = self
        copy.localFolder = localFolder.map(abbreviate)
        switch options {
        case .sftp(var sftp):
            sftp.ssh = abbreviate(sftp.ssh)
            copy.options = .sftp(sftp)
        case .scp(let ssh): copy.options = .scp(abbreviate(ssh))
        case .smb, .ftp, .s3, .webdav: break
        }
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, `protocol`, host, port, user, initialPath, reconnectAutomatically, maxTransferSessions, options
        case groupID, sortIndex, isFavourite, localFolder, syncWithICloud
    }

    /// Only `id`, `name`, `protocol` and `host` are required; any other missing key takes its default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(ConnectionID.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            protocol: try container.decode(ConnectionProtocol.self, forKey: .protocol),
            host: try container.decode(String.self, forKey: .host))
        port = try container.decodeIfPresent(UInt16.self, forKey: .port)
        user = try container.decodeIfPresent(String.self, forKey: .user)
        initialPath = try container.decodeIfPresent(String.self, forKey: .initialPath)
        reconnectAutomatically =
            try container.decodeIfPresent(Bool.self, forKey: .reconnectAutomatically) ?? reconnectAutomatically
        maxTransferSessions =
            try container.decodeIfPresent(Int.self, forKey: .maxTransferSessions) ?? maxTransferSessions
        switch `protocol` {
        case .sftp:
            options = .sftp(try container.decodeIfPresent(SFTPOptions.self, forKey: .options) ?? SFTPOptions())
        case .scp:
            options = .scp(try container.decodeIfPresent(SSHOptions.self, forKey: .options) ?? SSHOptions())
        case .smb:
            options = .smb(try container.decodeIfPresent(SMBOptions.self, forKey: .options) ?? SMBOptions())
        case .ftp, .ftpsExplicit, .ftpsImplicit:
            options = .ftp(try container.decodeIfPresent(FTPOptions.self, forKey: .options) ?? FTPOptions())
        case .s3:
            options = .s3(try container.decodeIfPresent(S3Options.self, forKey: .options) ?? S3Options())
        case .webdav:
            options = .webdav(try container.decodeIfPresent(WebDAVOptions.self, forKey: .options) ?? WebDAVOptions())
        }
        groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
        sortIndex = try container.decodeIfPresent(Int.self, forKey: .sortIndex) ?? sortIndex
        isFavourite = try container.decodeIfPresent(Bool.self, forKey: .isFavourite) ?? isFavourite
        localFolder = try container.decodeIfPresent(String.self, forKey: .localFolder)
        syncWithICloud = try container.decodeIfPresent(Bool.self, forKey: .syncWithICloud) ?? syncWithICloud
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(`protocol`, forKey: .protocol)
        try container.encode(host, forKey: .host)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encodeIfPresent(user, forKey: .user)
        try container.encodeIfPresent(initialPath, forKey: .initialPath)
        try container.encode(reconnectAutomatically, forKey: .reconnectAutomatically)
        try container.encode(maxTransferSessions, forKey: .maxTransferSessions)
        switch options {
        case .sftp(let sftp): try container.encode(sftp, forKey: .options)
        case .scp(let ssh): try container.encode(ssh, forKey: .options)
        case .smb(let smb): try container.encode(smb, forKey: .options)
        case .ftp(let ftp): try container.encode(ftp, forKey: .options)
        case .s3(let s3): try container.encode(s3, forKey: .options)
        case .webdav(let webdav): try container.encode(webdav, forKey: .options)
        }
        try container.encodeIfPresent(groupID, forKey: .groupID)
        try container.encode(sortIndex, forKey: .sortIndex)
        try container.encode(isFavourite, forKey: .isFavourite)
        try container.encodeIfPresent(localFolder, forKey: .localFolder)
        try container.encode(syncWithICloud, forKey: .syncWithICloud)
    }
}
