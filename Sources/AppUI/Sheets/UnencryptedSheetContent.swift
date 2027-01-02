import AppCore
import Foundation
import VFS

/// What the warning before the first password of an unencrypted connection says (security.md section 7.4). The name and
/// the host can come from an imported file, so they are escaped and cut.
struct UnencryptedSheetContent: Equatable {
    let title: String
    let body: String
    let addressLabel: String
    let address: String
    /// That Connect Anyway is remembered; nil for a connection that is not saved.
    let note: String?
    let warningLabel: String
    let cancelTitle: String
    let connectTitle: String

    init(_ connection: ConnectionSpec, isSaved: Bool, locale: Locale = .current) {
        func text(_ key: String.LocalizationValue) -> String {
            String(localized: key, bundle: .module, locale: locale)
        }
        let endpoint = connection.endpoint
        let host = VisibleName.isolated(serverText: endpoint.host)
        // An ad-hoc connection can have no name.
        let name = connection.name.isEmpty ? host : VisibleName.isolated(serverText: connection.name)
        title = text("unencrypted.title \(name)")
        // S3 signs its requests with the secret key, which does not travel.
        body = text(connection.protocol == .s3 ? "unencrypted.body.s3" : "unencrypted.body")
        addressLabel = text("unencrypted.label.address")
        address =
            (endpoint.port ?? connection.protocol.defaultPort).map {
                text("unencrypted.address \(host) \(String($0))")
            } ?? host
        note = isSaved ? text("unencrypted.note") : nil
        warningLabel = text("unencrypted.warning")
        cancelTitle = text("unencrypted.cancel")
        connectTitle = text("unencrypted.connect")
    }
}
