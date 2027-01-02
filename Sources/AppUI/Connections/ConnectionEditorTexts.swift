import AppCore
import Foundation
import PaneUI
import VFS

/// What the connection editor says (ui.md section 7, design-spec.md sections 10.2 and 10.3). Text for an error is made
/// from the case, never from what a server sent.
enum ConnectionEditorTexts {
    static func text(_ key: String.LocalizationValue, locale: Locale = .current) -> String {
        String(localized: key, bundle: .module, locale: locale)
    }

    static func label(_ field: ConnectionEditorField) -> String {
        switch field {
        case .name: text("connections.editor.field.name")
        case .protocol: text("connections.editor.field.protocol")
        case .group: text("connections.editor.field.group")
        case .host: text("connections.editor.field.host")
        case .port: text("connections.editor.field.port")
        case .user: text("connections.editor.field.user")
        case .authentication: text("connections.editor.field.authentication")
        case .privateKeyPath: text("connections.editor.field.privateKeyPath")
        case .password: text("connections.editor.field.password")
        case .passphrase: text("connections.editor.field.passphrase")
        case .initialPath: text("connections.editor.field.initialPath")
        case .localFolder: text("connections.editor.field.localFolder")
        case .reconnectAutomatically: text("connections.editor.field.reconnectAutomatically")
        case .maxTransferSessions: text("connections.editor.field.maxTransferSessions")
        case .useUserConfig: text("connections.editor.field.useUserConfig")
        case .agentSocketPath: text("connections.editor.field.agentSocketPath")
        case .jumpHost: text("connections.editor.field.jumpHost")
        case .fallBackToSCP: text("connections.editor.field.fallBackToSCP")
        case .fsyncAfterUpload: text("connections.editor.field.fsyncAfterUpload")
        case .anonymous: text("connections.editor.field.anonymous")
        case .mode: text("connections.editor.field.mode")
        case .encoding: text("connections.editor.field.encoding")
        case .serverTimeZone: text("connections.editor.field.serverTimeZone")
        case .listCommand: text("connections.editor.field.listCommand")
        case .keepAliveDuringTransfers: text("connections.editor.field.keepAliveDuringTransfers")
        }
    }

    /// What an empty field stands for (protocols.md sections 2.1 and 3.7), or that it is needed. nil when neither.
    static func placeholder(_ field: ConnectionEditorField, of protocol: ConnectionProtocol) -> String? {
        switch field {
        case .port: `protocol`.defaultPort.map { String($0) }
        case .user:
            if `protocol`.runsOverSSH {
                text("connections.editor.placeholder.user")
            } else if ConnectionOptions.defaults(for: `protocol`).ftp != nil {
                text("connections.editor.placeholder.userNeeded")
            } else {
                nil
            }
        case .initialPath: text("connections.editor.placeholder.initialPath")
        case .agentSocketPath: text("connections.editor.placeholder.agentSocketPath")
        case .jumpHost: text("connections.editor.placeholder.jumpHost")
        default: nil
        }
    }

    static func invalid(_ field: ConnectionEditorField) -> String {
        /// Without digit grouping.
        func range() -> (String, String) {
            guard case .integer(let range) = field.control else { return ("", "") }
            return (String(range.lowerBound), String(range.upperBound))
        }
        return switch field {
        case .name: text("connections.editor.invalid.name")
        case .host: text("connections.editor.invalid.host")
        case .port: text("connections.editor.invalid.port \(range().0) \(range().1)")
        case .user: text("connections.editor.invalid.user")
        case .initialPath: text("connections.editor.invalid.initialPath")
        case .localFolder: text("connections.editor.invalid.localFolder")
        case .maxTransferSessions: text("connections.editor.invalid.maxTransferSessions \(range().0) \(range().1)")
        case .privateKeyPath: text("connections.editor.invalid.privateKeyPath")
        case .agentSocketPath: text("connections.editor.invalid.agentSocketPath")
        case .jumpHost: text("connections.editor.invalid.jumpHost")
        case .serverTimeZone: text("connections.editor.invalid.serverTimeZone")
        case .protocol, .group, .authentication, .password, .passphrase, .reconnectAutomatically, .useUserConfig,
            .fallBackToSCP, .fsyncAfterUpload, .anonymous, .mode, .encoding, .listCommand, .keepAliveDuringTransfers:
            text("connections.editor.invalid.value")
        }
    }

    static func name(_ protocol: ConnectionProtocol) -> String {
        switch `protocol` {
        case .sftp: text("connections.editor.protocol.sftp")
        case .scp: text("connections.editor.protocol.scp")
        case .ftp: "FTP"
        case .ftpsExplicit: text("connections.editor.protocol.ftpsExplicit")
        case .ftpsImplicit: text("connections.editor.protocol.ftpsImplicit")
        case .s3: "S3"
        case .webdav: "WebDAV"
        case .smb: "SMB"
        }
    }

    static func name(_ authentication: SSHAuthentication) -> String {
        switch authentication {
        case .password: text("connections.editor.authentication.password")
        case .key: text("connections.editor.authentication.key")
        case .agent: text("connections.editor.authentication.agent")
        case .askEachTime: text("connections.editor.authentication.askEachTime")
        }
    }

    /// The start and the end of a fingerprint. All of it is in the popover.
    static func shortened(_ fingerprint: String) -> String {
        guard fingerprint.count > 20 else { return fingerprint }
        return "\(fingerprint.prefix(11))…\(fingerprint.suffix(6))"
    }

    // MARK: - The result of Test Connection and Connect

    struct Banner: Equatable {
        let isSuccess: Bool
        let title: String
        let message: String?
        /// For Show Details: the name of the case, never a message.
        let detail: String?
    }

    static func success(after duration: Duration?, locale: Locale = .current) -> Banner {
        let time = duration.map { duration in
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            let shown = seconds.formatted(.number.precision(.fractionLength(1)).locale(locale))
            return text("connections.editor.result.time \(shown)", locale: locale)
        }
        return Banner(
            isSuccess: true, title: text("connections.editor.result.success", locale: locale), message: time,
            detail: nil)
    }

    static func failure(_ error: VFSError) -> Banner {
        Banner(
            isSuccess: false, title: text("connections.editor.result.failure"), message: reason(error),
            detail: error.technicalDetail)
    }

    /// The reasons for transfers, except where they speak of an item or a transfer.
    private static func reason(_ error: VFSError) -> String? {
        switch error {
        case .notFound: text("connections.editor.reason.notFound")
        case .notADirectory: text("connections.editor.reason.notADirectory")
        case .permissionDenied: text("connections.editor.reason.permissionDenied")
        case .nameInvalid: text("connections.editor.reason.settingInvalid")
        // The name in the case may be text of the engine.
        case .hostNotFound: text("connections.editor.reason.hostNotFound")
        default: error.transferReason
        }
    }

    /// The field that a failure points at, and its message.
    static func field(markedBy error: VFSError) -> (field: ConnectionEditorField, message: String)? {
        switch error {
        case .hostNotFound: (.host, text("connections.editor.reason.hostNotFound"))
        case .connectionRefused: (.port, text("connections.editor.reason.portRefused"))
        default: nil
        }
    }
}
