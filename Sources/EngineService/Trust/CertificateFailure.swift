import VFS

/// What is wrong with a chain. Empty: the system trusts it.
enum CertificateFailure: Hashable, Sendable {
    case untrustedIssuer, hostNameMismatch, notValidNow, revoked
    /// Everything that is not in the exception table of security.md section 7.2. No exception is offered for it.
    case other
}

struct CertificateEvaluation: Sendable {
    var failures: Set<CertificateFailure>
    /// Leaf first.
    var chain: [CertificateSummary]
}
