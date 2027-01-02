import Diagnostics
import HTTPTransport
import S3Backend
import VFS
import WebDAVBackend

/// Makes the links of the S3 and WebDAV connections.
final class HTTPLinks: Sendable {
    private let evaluate: CertificateTrust.Evaluate
    private let openS3: HTTPLink.Open
    private let openWebDAV: HTTPLink.Open

    /// `openS3` and `openWebDAV` are for tests, which count the logins.
    init(
        evaluate: @escaping CertificateTrust.Evaluate = { try await SystemTrust().evaluate($0, host: $1) },
        openS3: @escaping HTTPLink.Open = { spec, checkServer, needCredential in
            let connection = try await S3Connection.open(
                spec, checkServer: checkServer, needCredential: needCredential)
            return HTTPLink.Connection(fileSystem: connection.fileSystem, close: connection.close)
        },
        openWebDAV: @escaping HTTPLink.Open = { spec, checkServer, needCredential in
            let connection = try await WebDAVConnection.open(
                spec, checkServer: checkServer, needCredential: needCredential)
            return HTTPLink.Connection(fileSystem: connection.fileSystem, close: connection.close)
        }
    ) {
        self.evaluate = evaluate
        self.openS3 = openS3
        self.openWebDAV = openWebDAV
    }

    /// A `BackendFactory`.
    func makeLink(_ spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        let open: HTTPLink.Open
        switch spec.options {
        case .s3: open = openS3
        case .webdav: open = openWebDAV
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
