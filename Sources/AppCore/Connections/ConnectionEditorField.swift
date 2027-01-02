import VFS

extension ConnectionProtocol {
    /// Test Connection would mount an SMB share (ui.md section 7).
    public var canBeTested: Bool { !isMountedBySystem }
}

/// The fields of the connection editor in display order (protocols.md sections 2.1, 3.7, 4.7, 6.9, 7.7 and 8.7; ui.md
/// section 7). For S3 `user` is the access key ID and `password` the secret key.
public enum ConnectionEditorField: String, CaseIterable, Sendable, Identifiable {
    case name, `protocol`, group
    case provider, url, endpoint, region
    case host, port, share, user
    case authentication, httpAuthentication, anonymous, privateKeyPath, password, passphrase
    case bucket
    case initialPath, localFolder
    case reconnectAutomatically, maxTransferSessions, useUserConfig, agentSocketPath, jumpHost, fallBackToSCP
    case fsyncAfterUpload
    case mode, encoding, serverTimeZone, listCommand, keepAliveDuringTransfers
    case pathStyle, sendACLHeaders, useSessionToken, profile

    public enum Control: Equatable, Sendable {
        case text
        case integer(ClosedRange<Int>)
        case toggle, popUp, secret, file, folder, remotePath
    }

    public enum Section: CaseIterable, Sendable {
        case identity, server, authentication, folders, options
    }

    public var id: Self { self }

    public var control: Control {
        switch self {
        case .name, .host, .user, .jumpHost, .serverTimeZone, .url, .endpoint, .region, .bucket, .share: .text
        case .port: .integer(1...65535)
        case .maxTransferSessions: .integer(ConnectionSpec.transferSessionRange)
        case .protocol, .group, .authentication, .mode, .encoding, .listCommand, .provider, .httpAuthentication,
            .profile:
            .popUp
        case .password, .passphrase: .secret
        case .privateKeyPath, .agentSocketPath: .file
        case .localFolder: .folder
        case .initialPath: .remotePath
        case .reconnectAutomatically, .useUserConfig, .fallBackToSCP, .fsyncAfterUpload, .anonymous,
            .keepAliveDuringTransfers, .pathStyle, .sendACLHeaders, .useSessionToken:
            .toggle
        }
    }

    public var section: Section {
        switch self {
        case .name, .protocol, .group: .identity
        case .host, .port, .share, .user, .provider, .url, .endpoint, .region: .server
        case .authentication, .httpAuthentication, .anonymous, .privateKeyPath, .password, .passphrase:
            .authentication
        case .bucket, .initialPath, .localFolder: .folders
        case .reconnectAutomatically, .maxTransferSessions, .useUserConfig, .agentSocketPath, .jumpHost,
            .fallBackToSCP, .fsyncAfterUpload, .mode, .encoding, .serverTimeZone, .listCommand,
            .keepAliveDuringTransfers, .pathStyle, .sendACLHeaders, .useSessionToken, .profile:
            .options
        }
    }

    /// In display order, for the options and authentication of this connection. An anonymous login has no user and no
    /// password. S3 and WebDAV have a URL instead of host and port. macOS mounts an SMB share and asks for its password,
    /// and nothing of the app reconnects it or opens sessions (ui.md section 7).
    public static func fields(of connection: ConnectionSpec) -> [ConnectionEditorField] {
        let authentication = connection.options.ssh?.authentication
        let ftp = connection.options.ftp
        let (s3, webdav) = (connection.options.s3 != nil, connection.options.webdav != nil)
        let byURL = connection.protocol.isAddressedByURL
        let bySystem = connection.protocol.isMountedBySystem
        return allCases.filter { field in
            switch field {
            case .name, .protocol, .group, .initialPath, .localFolder: true
            case .reconnectAutomatically, .maxTransferSessions: !bySystem
            case .share: bySystem
            case .host, .port: !byURL
            case .user: ftp?.anonymous != true
            case .anonymous, .mode, .encoding, .serverTimeZone, .listCommand, .keepAliveDuringTransfers: ftp != nil
            case .authentication, .useUserConfig, .agentSocketPath, .jumpHost: authentication != nil
            case .privateKeyPath, .passphrase: authentication == .key
            case .password: authentication == .password || ftp?.anonymous == false || byURL
            case .fallBackToSCP, .fsyncAfterUpload: connection.protocol == .sftp
            case .provider, .endpoint, .region, .bucket, .pathStyle, .sendACLHeaders, .useSessionToken: s3
            case .url, .httpAuthentication, .profile: webdav
            }
        }
    }

    /// Shown, but not edited: the endpoint of Amazon S3 follows the region.
    public func isReadOnly(in connection: ConnectionSpec) -> Bool {
        self == .endpoint && connection.options.s3?.provider == .aws
    }
}
