import AppCore
import Foundation
import VFS

/// What the sheet for a password, a passphrase or a one-time code says (design-spec.md section 11.4). Everything that
/// comes from outside is escaped. It never holds a secret.
struct CredentialSheetContent: Equatable {
    let title: String
    let subtitle: String
    let userLabel: String
    /// Nil when the connection has none.
    let user: String?
    let fieldLabel: String
    /// Nil where the secret cannot be remembered.
    let rememberTitle: String?
    let message: String?
    /// The prompt of the server, quoted; only for what is not a password or a passphrase.
    let quote: String?
    let quoteSource: String?
    let warningLabel: String
    let cancelTitle: String
    let submitTitle: String

    init(_ question: CredentialQuestion, locale: Locale = .current) {
        func text(_ key: String.LocalizationValue) -> String {
            String(localized: key, bundle: .module, locale: locale)
        }
        let connection = question.connection
        let host = VisibleName.isolated(connection.host)
        let userName = connection.user.flatMap { $0.isEmpty ? nil : VisibleName.isolated($0) }
        subtitle = text("credential.subtitle \(host) \(connection.protocol.shownName)")
        userLabel = text("credential.user")
        user = userName
        warningLabel = text("credential.warning")
        cancelTitle = text("credential.cancel")

        /// Otherwise it is good for one time only.
        let isStored: Bool
        let rejected: String
        switch question.request.kind {
        case .password:
            title = text("credential.password.title \(userName ?? host)")
            fieldLabel = text("credential.password.field")
            rejected = text("credential.password.rejected")
            isStored = true
        case .keyPassphrase:
            if let file = question.request.keyPath?.split(separator: "/").last {
                title = text("credential.passphrase.title \(VisibleName.isolated(String(file)))")
            } else {
                title = text("credential.passphrase.titleWithoutFile")
            }
            fieldLabel = text("credential.passphrase.field")
            rejected = text("credential.passphrase.rejected")
            isStored = true
        // Another kind has no sheet of its own yet, and is safest as a code: not remembered.
        case .oneTimeCode, .s3SecretKey, .s3SessionToken, .archivePassword:
            title = text("credential.code.title")
            fieldLabel = text("credential.code.field")
            rejected = text("credential.code.rejected")
            isStored = false
        }
        submitTitle = isStored ? text("credential.connect") : text("credential.continue")
        rememberTitle = isStored && question.offersRemember ? text("credential.remember") : nil
        quote =
            isStored
            ? nil : text("credential.code.quote \(VisibleName.isolated(serverText: question.request.prompt))")
        quoteSource = isStored ? nil : text("credential.code.source")
        message =
            switch question.note {
            case .rejected: rejected
            case .endpointChanged: text("credential.endpointChanged")
            case nil: nil
            }
    }
}

extension ConnectionProtocol {
    /// Names of protocols, which are the same in every language.
    fileprivate var shownName: String {
        switch self {
        case .sftp: "SFTP"
        case .scp: "SCP"
        case .ftp: "FTP"
        case .ftpsExplicit, .ftpsImplicit: "FTPS"
        case .s3: "S3"
        case .webdav: "WebDAV"
        case .smb: "SMB"
        }
    }
}
