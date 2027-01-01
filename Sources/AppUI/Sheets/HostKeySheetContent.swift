import AppCore
import Diagnostics
import Foundation
import VFS

/// What the sheets for an unknown and a changed host key say (design-spec.md sections 11.1 and 11.2, security.md
/// sections 6.2 and 6.3). Everything that comes from outside is escaped.
struct HostKeySheetContent: Equatable {
    struct Changed: Equatable {
        let trustedHeading: String
        let trustedFingerprint: String
        /// Nil if the date is not known.
        let trustedOn: String?
        let offeredHeading: String
        /// Why there is no Replace button; nil if there is one.
        let obstacle: String?
        /// What Copy Details copies.
        let details: String
        let copyTitle: String
        let replaceTitle: String
        let confirmTitle: String
        let confirmText: String
        let backTitle: String
        let confirmButton: String
    }

    let title: String
    let body: String
    let addressLabel: String
    let address: String
    let keyTypeLabel: String
    let keyType: String
    let fingerprintLabel: String
    /// The offered key.
    let fingerprint: String
    let copyFingerprintTitle: String
    let warningLabel: String
    let cancelTitle: String
    let connectOnceTitle: String
    let trustTitle: String
    let disconnectTitle: String
    /// Nil for a key that is seen for the first time.
    let changed: Changed?

    init(_ request: HostKeyRequest, locale: Locale = .current, timeZone: TimeZone = .current) {
        func text(_ key: String.LocalizationValue) -> String {
            String(localized: key, bundle: .module, locale: locale)
        }
        let host = VisibleName.isolated(request.host)
        let port = String(request.port)
        address = text("hostKey.address \(host) \(port)")
        addressLabel = text("hostKey.label.address")
        keyType = VisibleName.isolated(request.keyType)
        keyTypeLabel = text("hostKey.label.keyType")
        fingerprint = ServerText.escaped(request.fingerprint)
        fingerprintLabel = text("hostKey.label.fingerprint")
        copyFingerprintTitle = text("hostKey.copyFingerprint")
        warningLabel = text("hostKey.warning")
        cancelTitle = text("hostKey.cancel")
        connectOnceTitle = text("hostKey.connectOnce")
        trustTitle = text("hostKey.trust")
        disconnectTitle = text("hostKey.disconnect")

        guard case .changed(let trusted) = request.state else {
            title = text("hostKey.unknown.title \(host)")
            body = text("hostKey.unknown.body")
            changed = nil
            return
        }
        title = text("hostKey.changed.title \(host)")
        body = text("hostKey.changed.body")
        let old = trusted.fingerprint.map(ServerText.escaped) ?? text("hostKey.changed.unknownFingerprint")
        let date = trusted.trustedAt?.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: timeZone))
        // Without the isolation characters, which would end up in whatever it is pasted into.
        let plainHost = ServerText.escaped(request.host)
        let plainType = ServerText.escaped(request.keyType)
        changed = Changed(
            trustedHeading: text("hostKey.changed.trusted"), trustedFingerprint: old,
            trustedOn: date.map { text("hostKey.changed.trustedOn \($0)") },
            offeredHeading: text("hostKey.changed.offered"),
            obstacle: trusted.isReplaceable
                ? nil : text("hostKey.changed.notReplaceable \(VisibleName.isolated(trusted.file)) \(trusted.line)"),
            details: text("hostKey.changed.details \(plainHost) \(port) \(old) \(plainType) \(fingerprint)"),
            copyTitle: text("hostKey.changed.copyDetails"), replaceTitle: text("hostKey.changed.replace"),
            confirmTitle: text("hostKey.replace.title \(host)"), confirmText: text("hostKey.replace.text"),
            backTitle: text("hostKey.cancel"), confirmButton: text("hostKey.replace.button"))
    }
}
