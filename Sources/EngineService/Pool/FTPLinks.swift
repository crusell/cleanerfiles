import FTPBackend
import VFS

/// Makes the links of the FTP and FTPS connections.
final class FTPLinks: Sendable {
    private let clock: any Clock<Duration>
    private let limits: FTPTimeLimits
    private let evaluate: CertificateTrust.Evaluate
    private let open: FTPLink.Open

    /// `limits` without its `keepAlive`, which comes with the context of each link. Only tests give `open`.
    init(
        clock: any Clock<Duration> = SuspendingClock(), limits: FTPTimeLimits = FTPTimeLimits(),
        evaluate: @escaping CertificateTrust.Evaluate = { try await SystemTrust().evaluate($0, host: $1) },
        open: @escaping FTPLink.Open = {
            try await FTPConnection.open($0, verifyCertificate: $1, needCredential: $2, limits: $3, clock: $4)
        }
    ) {
        self.clock = clock
        self.limits = limits
        self.evaluate = evaluate
        self.open = open
    }

    /// A `BackendFactory`.
    func makeLink(_ spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        guard spec.options.ftp != nil, let port = spec.port ?? spec.protocol.defaultPort else {
            throw VFSError.nameInvalid(ConnectionField.options.rawValue)
        }
        var limits = limits
        limits.keepAlive = context.keepAlive
        // Plain FTP has no certificate.
        let trust =
            spec.isUnencrypted
            ? nil
            : CertificateTrust(
                connection: spec.id, host: spec.host, port: port, pin: context.certificatePin, evaluate: evaluate)
        return FTPLink(spec: spec, trust: trust, limits: limits, clock: clock, open: open)
    }
}
