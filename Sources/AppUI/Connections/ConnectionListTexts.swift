import AppCore
import ConnectionStore
import EngineProtocol
import Foundation
import VFS

/// What the list of connections, its dialogs and the import sheet say (ui.md section 7, design-spec.md sections 10.1
/// and 10.3). Names from the library or from an imported file are shown as plain text.
@MainActor enum ConnectionListTexts {
    static func text(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: .module)
    }

    /// "SFTP · user", or the protocol alone when the connection names no user.
    static func detail(_ connection: ConnectionSpec) -> String {
        let name = shortName(connection.protocol)
        guard let user = connection.user, !user.isEmpty else { return name }
        return detail(name, VisibleName.isolated(user))
    }

    static func detail(_ first: String, _ second: String) -> String {
        text("connections.row.detail \(first) \(second)")
    }

    /// The acronym, which is the same in every language.
    static func shortName(_ protocol: ConnectionProtocol) -> String {
        switch `protocol` {
        case .sftp: "SFTP"
        case .scp: "SCP"
        case .ftp: "FTP"
        case .ftpsExplicit, .ftpsImplicit: "FTPS"
        case .s3: "S3"
        case .webdav: "WebDAV"
        case .smb: "SMB"
        }
    }

    /// The symbols of design-spec.md section 8.
    static func symbol(_ protocol: ConnectionProtocol) -> String {
        switch `protocol` {
        case .sftp, .scp, .ftp, .ftpsExplicit, .ftpsImplicit, .smb: "server.rack"
        case .s3: "cloud"
        case .webdav: "globe"
        }
    }

    struct Status: Equatable {
        let symbol: String
        let text: String
    }

    /// `isBusy`: the app is testing or opening the connection, which the engine may not have said yet.
    static func status(_ state: ConnectionState?, isBusy: Bool) -> Status {
        let connecting = Status(symbol: "circle.dotted", text: text("connections.status.connecting"))
        if isBusy { return connecting }
        switch state {
        case .connected:
            return Status(symbol: "checkmark.circle.fill", text: text("connections.status.connected"))
        case .connecting:
            return connecting
        case .reconnecting:
            return Status(symbol: "arrow.triangle.2.circlepath", text: text("connections.status.reconnecting"))
        case .disconnected(.failed):
            return Status(symbol: "exclamationmark.triangle.fill", text: text("connections.status.failed"))
        case .disconnected, nil:
            return Status(symbol: "circle", text: text("connections.status.none"))
        }
    }

    static func deleteTitle(_ ids: Set<ConnectionID>, in list: ConnectionListModel) -> String {
        if ids.count == 1, let connection = ids.first.flatMap(list.connection) {
            return text("connections.delete.titleNamed \(VisibleName.isolated(connection.name))")
        }
        return text("connections.delete.title \(ids.count)")
    }

    static func deleteMessage(_ count: Int) -> String {
        text("connections.delete.message \(count)")
    }

    static func failure(_ failure: ConnectionImportChoice.Failure) -> String {
        switch failure {
        case .tooLarge: text("connections.import.failure.tooLarge")
        case .notAnExport: text("connections.import.failure.notAnExport")
        case .newerVersion: text("connections.import.failure.newerVersion")
        case .unreadable: text("connections.import.failure.unreadable")
        case .hostsUnavailable: text("connections.import.failure.hostsUnavailable")
        }
    }

    static func reason(_ reason: ConnectionImport.Reason) -> String {
        switch reason {
        case .unknownProtocol: text("connections.import.reason.unknownProtocol")
        case .malformed: text("connections.import.reason.malformed")
        case .invalid(let field): text("connections.import.reason.invalid \(name(field))")
        }
    }

    private static func name(_ field: ConnectionField) -> String {
        switch field {
        case .name: ConnectionEditorTexts.label(.name)
        case .host: ConnectionEditorTexts.label(.host)
        case .port: ConnectionEditorTexts.label(.port)
        case .user: ConnectionEditorTexts.label(.user)
        case .initialPath: ConnectionEditorTexts.label(.initialPath)
        case .maxTransferSessions: ConnectionEditorTexts.label(.maxTransferSessions)
        case .localFolder: ConnectionEditorTexts.label(.localFolder)
        case .authentication: ConnectionEditorTexts.label(.authentication)
        case .privateKeyPath: ConnectionEditorTexts.label(.privateKeyPath)
        case .agentSocketPath: ConnectionEditorTexts.label(.agentSocketPath)
        case .jumpHost: ConnectionEditorTexts.label(.jumpHost)
        case .options: text("connections.import.field.options")
        case .share: text("connections.import.field.share")
        }
    }
}
