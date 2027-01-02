import Diagnostics
import HTTPTransport
import S3Backend
import VFS
import WebDAVBackend

/// Makes the links of the S3 and WebDAV connections.
final class HTTPLinks: Sendable {
    private let evaluate: CertificateTrust.Evaluate
    private let open: HTTPLink.Open?

    /// `open` is for tests, which count the logins; nil opens the backend of the protocol.
    init(
        evaluate: @escaping CertificateTrust.Evaluate = { try await SystemTrust().evaluate($0, host: $1) },
        open: HTTPLink.Open? = nil
    ) {
        self.evaluate = evaluate
        self.open = open
    }

    /// A `BackendFactory`.
    func makeLink(_ spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        let open: HTTPLink.Open
        switch spec.options {
        case .s3: open = self.open ?? S3Connection.open
        case .webdav: open = self.open ?? WebDAVConnection.open
        case .sftp, .scp, .smb, .ftp: throw VFSError.nameInvalid(ConnectionField.options.rawValue)
        }
        let endpoint = spec.endpoint
        // Plain HTTP has no certificate.
        let trust =
            spec.isUnencrypted
            ? nil
            : CertificateTrust(
                connection: spec.id, host: endpoint.host, port: endpoint.port ?? 443, pin: context.certificatePin,
                evaluate: evaluate)
        return HTTPLink(spec: spec, trust: trust, open: open)
    }
}
