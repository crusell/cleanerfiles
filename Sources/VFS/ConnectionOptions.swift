import Foundation

public enum ConnectionProtocol: String, Codable, CaseIterable, Sendable {
    case sftp, scp, ftp, ftpsExplicit, ftpsImplicit, s3, webdav, smb

    /// nil for a protocol whose port comes from a URL.
    public var defaultPort: UInt16? {
        switch self {
        case .sftp, .scp: SSHOptions.defaultPort
        case .ftp, .ftpsExplicit: 21
        case .ftpsImplicit: 990
        case .s3, .webdav: nil
        case .smb: 445
        }
    }

    /// S3 and WebDAV: an endpoint or URL takes the place of host and port.
    public var isAddressedByURL: Bool { self == .s3 || self == .webdav }

    /// macOS mounts the share, and there is no backend (ADR 0020).
    public var isMountedBySystem: Bool { self == .smb }

    package var runsOverSSH: Bool { self == .sftp || self == .scp }

    /// SCP has no Ask Each Time (protocols.md section 3.7).
    package func allows(_ authentication: SSHAuthentication) -> Bool {
        self != .scp || authentication != .askEachTime
    }
}

public enum SSHAuthentication: String, Codable, CaseIterable, Sendable {
    case agent, key, password, askEachTime
}

/// The options of protocols.md section 3.7. A missing key takes its default when decoded.
public struct SSHOptions: Hashable, Codable, Sendable {
    package static let defaultPort: UInt16 = 22

    public var authentication: SSHAuthentication = .agent
    /// Used when `authentication` is `key`.
    public var privateKeyPath: String? = nil
    public var useUserConfig = true
    /// Empty means `IdentityAgent` or `SSH_AUTH_SOCK`.
    public var agentSocketPath = ""
    /// `[user@]host[:port]`, or empty.
    public var jumpHost = ""

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case authentication = "ssh.authentication"
        case privateKeyPath = "ssh.privateKeyPath"
        case useUserConfig = "ssh.useUserConfig"
        case agentSocketPath = "ssh.agentSocketPath"
        case jumpHost = "ssh.jumpHost"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        authentication =
            try container.decodeIfPresent(SSHAuthentication.self, forKey: .authentication) ?? authentication
        privateKeyPath = try container.decodeIfPresent(String.self, forKey: .privateKeyPath)
        useUserConfig = try container.decodeIfPresent(Bool.self, forKey: .useUserConfig) ?? useUserConfig
        agentSocketPath = try container.decodeIfPresent(String.self, forKey: .agentSocketPath) ?? agentSocketPath
        jumpHost = try container.decodeIfPresent(String.self, forKey: .jumpHost) ?? jumpHost
    }
}

/// The options of protocols.md section 4.7. The SSH options are encoded into the same object, not a nested one.
public struct SFTPOptions: Hashable, Codable, Sendable {
    public var ssh = SSHOptions()
    public var fallBackToSCP = true
    public var fsyncAfterUpload = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case fallBackToSCP = "ssh.fallBackToSCP"
        case fsyncAfterUpload = "sftp.fsyncAfterUpload"
    }

    public init(from decoder: any Decoder) throws {
        ssh = try SSHOptions(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fallBackToSCP = try container.decodeIfPresent(Bool.self, forKey: .fallBackToSCP) ?? fallBackToSCP
        fsyncAfterUpload = try container.decodeIfPresent(Bool.self, forKey: .fsyncAfterUpload) ?? fsyncAfterUpload
    }

    public func encode(to encoder: any Encoder) throws {
        try ssh.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fallBackToSCP, forKey: .fallBackToSCP)
        try container.encode(fsyncAfterUpload, forKey: .fsyncAfterUpload)
    }
}

/// The option of protocols.md section 2.1, "SMB".
public struct SMBOptions: Hashable, Codable, Sendable {
    /// Empty means that the user picks a share in a window of macOS.
    public var share = ""

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case share = "smb.share"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        share = try container.decodeIfPresent(String.self, forKey: .share) ?? share
    }
}

/// The per-protocol option record. `ConnectionSpec` codes it, because its shape depends on the protocol.
public enum ConnectionOptions: Hashable, Sendable {
    case sftp(SFTPOptions)
    case scp(SSHOptions)
    case smb(SMBOptions)
    /// For `ftp`, `ftpsExplicit` and `ftpsImplicit`.
    case ftp(FTPOptions)
    case s3(S3Options)
    case webdav(WebDAVOptions)

    public static func defaults(for protocol: ConnectionProtocol) -> ConnectionOptions {
        switch `protocol` {
        case .sftp: .sftp(SFTPOptions())
        case .scp: .scp(SSHOptions())
        case .smb: .smb(SMBOptions())
        case .ftp, .ftpsExplicit, .ftpsImplicit: .ftp(FTPOptions())
        case .s3: .s3(S3Options())
        case .webdav: .webdav(WebDAVOptions())
        }
    }

    /// nil for a protocol that does not run over ssh.
    package var ssh: SSHOptions? {
        switch self {
        case .sftp(let options): options.ssh
        case .scp(let options): options
        case .smb, .ftp, .s3, .webdav: nil
        }
    }

    /// nil for a protocol that is not FTP.
    public var ftp: FTPOptions? {
        if case .ftp(let options) = self { options } else { nil }
    }

    /// nil for a protocol that is not S3.
    public var s3: S3Options? {
        if case .s3(let options) = self { options } else { nil }
    }

    /// nil for a protocol that is not WebDAV.
    public var webdav: WebDAVOptions? {
        if case .webdav(let options) = self { options } else { nil }
    }
}
