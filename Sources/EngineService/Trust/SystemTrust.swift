import CryptoKit
import Diagnostics
import Foundation
import Security
import VFS

private let log = Log(.engineService)

/// The system trust evaluation (security.md section 7.1).
struct SystemTrust: Sendable {
    /// `SecTrustEvaluateWithError` blocks and can use the network, so it gets no thread of the cooperative pool.
    private static let queue = DispatchQueue(label: "org.crusell.cleanerfiles.SystemTrust", attributes: .concurrent)
    private static let summaryLimit = 10
    private static let nameLimit = 200

    private let extraAnchors: [Data]

    /// `extraAnchors` (DER) is for tests only; the engine never passes any.
    init(extraAnchors: [Data] = []) {
        self.extraAnchors = extraAnchors
    }

    /// DER, leaf first. Takes as long as the system does, also after a cancellation.
    func evaluate(_ chain: [Data], host: String) async throws -> CertificateEvaluation {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async { continuation.resume(with: Result { try evaluateNow(chain, host: host) }) }
        }
    }

    private func evaluateNow(_ chain: [Data], host: String) throws -> CertificateEvaluation {
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        // Without this check the next certificate would be taken for the leaf.
        guard let first = chain.first, let leaf = certificates.first, SecCertificateCopyData(leaf) as Data == first
        else { throw VFSError.certificateRejected(reason: "The server sent no certificate that can be read.") }
        let failures = try failures(of: certificates, host: host)
        // Only a question shows them.
        let shown = failures.isEmpty ? [] : certificates.prefix(Self.summaryLimit)
        return CertificateEvaluation(failures: failures, chain: shown.map(Self.summary))
    }

    // MARK: Failures

    /// The system names one failure only. So one that can be excused is excused and the chain evaluated again, until
    /// nothing else is found. The system names a revocation before everything else.
    ///
    /// What it cannot tell: whether a certificate of an unknown issuer is revoked, because only a known issuer can say
    /// so, and whether any certificate is, when it has no answer about it (it then reports no failure). Behind an
    /// unknown issuer nothing more is looked for: the host name and the dates can then be wrong too.
    private func failures(of certificates: [SecCertificate], host: String) throws -> Set<CertificateFailure> {
        var found: Set<CertificateFailure> = []
        var host: String? = host
        var date: Date?
        while true {
            let policy = SecPolicyCreateSSL(true, host as CFString?)
            let (failure, isFinal, built) = try evaluateOnce(certificates, policy, at: date)
            switch failure {
            case nil: return found
            case .hostNameMismatch where host != nil:
                found.insert(.hostNameMismatch)
                host = nil
            case .notValidNow where date == nil:
                found.insert(.notValidNow)
                date = Self.sharedDate(of: built)
                // No moment suits all of them, so there is none at which to look further.
                if date == nil { return found }
            case .other where !isFinal:
                // The system names a key that is too short or a validity that is too long before the unknown issuer.
                // A basic evaluation knows no such rules. It only tells whether the issuer is known.
                let basic = try evaluateOnce(certificates, SecPolicyCreateBasicX509(), at: date).failure
                return found.union([basic == .untrustedIssuer ? .untrustedIssuer : .other])
            case let failure?: return found.union([failure])
            }
        }
    }

    /// No failure: the system trusts the chain. A final one is not a matter of rules that are too strict. `built` is
    /// the chain that the system has made of the certificates and its own.
    private func evaluateOnce(
        _ certificates: [SecCertificate], _ policy: SecPolicy, at date: Date?
    ) throws -> (failure: CertificateFailure?, isFinal: Bool, built: [SecCertificate]) {
        var created: SecTrust?
        var status = SecTrustCreateWithCertificates(certificates as CFArray, policy, &created)
        guard status == errSecSuccess, let trust = created else { throw Self.noEvaluation(status) }
        if !extraAnchors.isEmpty {
            let anchors = extraAnchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            status = SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            guard status == errSecSuccess else { throw Self.noEvaluation(status) }
        }
        if let date {
            status = SecTrustSetVerifyDate(trust, date as CFDate)
            guard status == errSecSuccess else { throw Self.noEvaluation(status) }
        }
        var error: CFError?
        let isTrusted = SecTrustEvaluateWithError(trust, &error)
        let built = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
        if isTrusted { return (nil, false, built) }
        let code = error.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0)) }
        if code == errSecCertificateRevoked { return (.revoked, true, built) }
        // Only what the system calls recoverable can be excused, thus no certificate that the user has denied in the
        // trust settings.
        var result = SecTrustResultType.invalid
        guard SecTrustGetTrustResult(trust, &result) == errSecSuccess, result == .recoverableTrustFailure else {
            return (.other, true, built)
        }
        return (Self.failure(code), false, built)
    }

    private static func failure(_ code: OSStatus?) -> CertificateFailure {
        switch code {
        case errSecNotTrusted, errSecCreateChainFailed: return .untrustedIssuer
        case errSecHostNameMismatch: return .hostNameMismatch
        case errSecCertificateExpired, errSecCertificateNotValidYet: return .notValidNow
        default:
            log.info("The system refuses a certificate: error \(.public(code.map { String($0) } ?? "unknown"))")
            return .other
        }
    }

    private static func noEvaluation(_ status: OSStatus) -> VFSError {
        log.warning("A certificate could not be evaluated: error \(.public(String(status)))")
        return .certificateRejected(reason: "The certificate could not be evaluated.")
    }

    /// The middle of the time in which all of them are valid.
    private static func sharedDate(of certificates: [SecCertificate]) -> Date? {
        let dates = certificates.map(validity)
        guard let first = dates.map(\.notBefore).max(), let last = dates.map(\.notAfter).min(), first < last else {
            return nil
        }
        return first + last.timeIntervalSince(first) / 2
    }

    // MARK: Summaries

    private static func summary(_ certificate: SecCertificate) -> CertificateSummary {
        let keys = [kSecOIDX509V1SubjectName, kSecOIDX509V1IssuerName] as CFArray
        let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: [String: Any]] ?? [:]
        let (notBefore, notAfter) = validity(certificate)
        return CertificateSummary(
            subject: name(values[kSecOIDX509V1SubjectName as String]),
            issuer: name(values[kSecOIDX509V1IssuerName as String]), notBefore: notBefore, notAfter: notAfter,
            sha256: Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data)))
    }

    private static func validity(_ certificate: SecCertificate) -> (notBefore: Date, notAfter: Date) {
        // Without a date it was never valid.
        (
            SecCertificateCopyNotValidBeforeDate(certificate) as Date? ?? .distantFuture,
            SecCertificateCopyNotValidAfterDate(certificate) as Date? ?? .distantPast
        )
    }

    /// The common name, else the organisation, else the last part that there is. Text of the server: it can hold
    /// anything, and is only cut here.
    private static func name(_ property: [String: Any]?) -> String {
        let parts = property?[kSecPropertyKeyValue as String] as? [[String: Any]] ?? []
        func text(_ part: [String: Any]) -> String? { part[kSecPropertyKeyValue as String] as? String }
        func first(_ identifier: CFString) -> String? {
            parts.first { $0[kSecPropertyKeyLabel as String] as? String == identifier as String }.flatMap(text)
        }
        let name = first(kSecOIDCommonName) ?? first(kSecOIDOrganizationName) ?? parts.last.flatMap(text) ?? ""
        // Scalars, because one character can have any number of them.
        return String(String.UnicodeScalarView(name.unicodeScalars.prefix(nameLimit)))
    }
}
