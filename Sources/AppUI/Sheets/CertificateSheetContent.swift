import Foundation
import VFS

/// What the sheet for a certificate that failed its check says (design-spec.md section 11.3, security.md section 7.2).
/// Names from the certificate and the host are untrusted: they are escaped, cut and, in a field, quoted.
struct CertificateSheetContent: Equatable {
    struct Row: Equatable, Hashable {
        let label: String
        let value: String
        var isMonospaced = false
    }

    struct Certificate: Equatable, Hashable {
        let heading: String
        let rows: [Row]
    }

    /// The second step, which only a changed certificate has.
    struct Confirmation: Equatable {
        let title: String
        let text: String
        let backTitle: String
        let button: String
    }

    let title: String
    let body: String
    /// The address, then the server's own certificate.
    let leaf: [Row]
    /// Every certificate that the server sent, its own first.
    let chain: [Certificate]
    /// Says that there is no certificate to show; nil if there is one.
    let missing: String?
    /// What an exception covers; nil for a changed certificate, whose confirmation says it.
    let note: String?
    let leafLabel: String
    let detailsLabel: String
    let warningLabel: String
    let cancelTitle: String
    let showTitle: String
    let hideTitle: String
    let shownState: String
    let hiddenState: String
    let continueTitle: String
    let confirmation: Confirmation?

    /// An exception is for the server's certificate, so there is none without one.
    var canContinue: Bool { !chain.isEmpty }

    init(_ request: CertificateRequest, locale: Locale = .current, timeZone: TimeZone = .current) {
        func text(_ key: String.LocalizationValue) -> String {
            String(localized: key, bundle: .module, locale: locale)
        }
        let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone)
        func rows(_ certificate: CertificateSummary) -> [Row] {
            func name(_ value: String) -> String {
                text("certificate.quoted \(VisibleName.isolated(serverText: value))")
            }
            let fingerprint = certificate.sha256.map { String(format: "%02X", $0) }.joined(separator: " ")
            return [
                Row(label: text("certificate.label.fingerprint"), value: fingerprint, isMonospaced: true),
                Row(label: text("certificate.label.name"), value: name(certificate.subject)),
                Row(label: text("certificate.label.issuer"), value: name(certificate.issuer)),
                Row(label: text("certificate.label.notBefore"), value: certificate.notBefore.formatted(format)),
                Row(label: text("certificate.label.notAfter"), value: certificate.notAfter.formatted(format)),
            ]
        }

        let host = VisibleName.isolated(serverText: request.host)
        let address = Row(
            label: text("certificate.label.address"),
            value: text("certificate.address \(host) \(String(request.port))"))
        leaf = [address] + (request.chain.first.map(rows) ?? [])
        chain = request.chain.enumerated().map { index, certificate in
            Certificate(
                heading: text("certificate.position \(index + 1) \(request.chain.count)"), rows: rows(certificate))
        }
        missing = request.chain.isEmpty ? text("certificate.missing") : nil
        leafLabel = text("certificate.leaf")
        detailsLabel = text("certificate.chain")
        warningLabel = text("certificate.warning")
        cancelTitle = text("certificate.cancel")
        showTitle = text("certificate.show")
        hideTitle = text("certificate.hide")
        shownState = text("certificate.shown")
        hiddenState = text("certificate.hidden")

        if request.problem == .pinChanged {
            title = text("certificate.changed.title \(host)")
            body = text("certificate.changed.body")
            note = nil
            continueTitle = text("certificate.changed.continue")
            confirmation = Confirmation(
                title: text("certificate.confirm.title \(host)"), text: text("certificate.confirm.text"),
                backTitle: text("certificate.cancel"), button: text("certificate.continue"))
            return
        }
        title = text("certificate.title \(host)")
        body =
            switch request.problem {
            case .hostNameMismatch: text("certificate.body.hostNameMismatch")
            case .notValidNow: text("certificate.body.notValidNow")
            case .untrustedIssuer, .pinChanged: text("certificate.body.untrustedIssuer")
            }
        note = text("certificate.note")
        continueTitle = text("certificate.continue")
        confirmation = nil
    }
}
