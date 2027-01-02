import VFS

extension ConnectionProtocol {
    /// The editor has a form for its options. Only these can be added and tested.
    public var hasForm: Bool {
        switch self {
        case .sftp, .scp, .ftp, .ftpsExplicit, .ftpsImplicit: true
        case .s3, .webdav, .smb: false
        }
    }

    public static var withForm: [ConnectionProtocol] { allCases.filter(\.hasForm) }
}

/// The fields of the connection editor in display order (protocols.md sections 2.1, 3.7, 4.7 and 6.9; ui.md section 7).
public enum ConnectionEditorField: String, CaseIterable, Sendable, Identifiable {
    case name, `protocol`, group
    case host, port, user
    case authentication, anonymous, privateKeyPath, password, passphrase
    case initialPath, localFolder
    case reconnectAutomatically, maxTransferSessions, useUserConfig, agentSocketPath, jumpHost, fallBackToSCP
    case fsyncAfterUpload
    case mode, encoding, serverTimeZone, listCommand, keepAliveDuringTransfers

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
        case .name, .host, .user, .jumpHost, .serverTimeZone: .text
        case .port: .integer(1...65535)
        case .maxTransferSessions: .integer(ConnectionSpec.transferSessionRange)
        case .protocol, .group, .authentication, .mode, .encoding, .listCommand: .popUp
        case .password, .passphrase: .secret
        case .privateKeyPath, .agentSocketPath: .file
        case .localFolder: .folder
        case .initialPath: .remotePath
        case .reconnectAutomatically, .useUserConfig, .fallBackToSCP, .fsyncAfterUpload, .anonymous,
            .keepAliveDuringTransfers:
            .toggle
        }
    }

    public var section: Section {
        switch self {
        case .name, .protocol, .group: .identity
        case .host, .port, .user: .server
        case .authentication, .anonymous, .privateKeyPath, .password, .passphrase: .authentication
        case .initialPath, .localFolder: .folders
        case .reconnectAutomatically, .maxTransferSessions, .useUserConfig, .agentSocketPath, .jumpHost,
            .fallBackToSCP, .fsyncAfterUpload, .mode, .encoding, .serverTimeZone, .listCommand,
            .keepAliveDuringTransfers:
            .options
        }
    }

    /// In display order, for the options and authentication of this connection. SFTP, SCP, FTP and FTPS have all their
    /// fields, any other protocol only the common ones. An anonymous login has no user and no password.
    public static func fields(of connection: ConnectionSpec) -> [ConnectionEditorField] {
        let authentication = connection.options.ssh?.authentication
        let ftp = connection.options.ftp
        return allCases.filter { field in
            switch field {
            case .name, .protocol, .group, .host, .port, .initialPath, .localFolder, .reconnectAutomatically,
                .maxTransferSessions:
                true
            case .user: ftp?.anonymous != true
            case .anonymous, .mode, .encoding, .serverTimeZone, .listCommand, .keepAliveDuringTransfers: ftp != nil
            case .authentication, .useUserConfig, .agentSocketPath, .jumpHost: authentication != nil
            case .privateKeyPath, .passphrase: authentication == .key
            case .password: authentication == .password || ftp?.anonymous == false
            case .fallBackToSCP, .fsyncAfterUpload: connection.protocol == .sftp
            }
        }
    }
}
