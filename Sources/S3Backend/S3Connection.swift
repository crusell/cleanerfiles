import Diagnostics
import Foundation
import HTTPTransport
import VFS

/// Opens the S3 connection of a `ConnectionSpec`.
public enum S3Connection {
    /// Asks for the secret key, and for the session token when the connection uses one, and returns when one signed
    /// request has succeeded (protocols.md section 7.2). Without `checkServer` the system decides on the certificate.
    public static func open(
        _ spec: ConnectionSpec, checkServer: HTTPTransport.ServerTrustHook?,
        needCredential: @escaping @Sendable (CredentialRequest) async throws -> Secret
    ) async throws -> HTTPConnection {
        try spec.validate()
        guard let s3 = spec.options.s3 else { throw VFSError.nameInvalid(ConnectionField.options.rawValue) }
        guard let endpoint = spec.addressURL else { throw VFSError.nameInvalid(ConnectionField.endpoint.rawValue) }
        let configuration = S3Configuration(
            endpoint: endpoint, region: s3.region, bucket: s3.bucket.isEmpty ? nil : s3.bucket,
            usesPathStyle: s3.pathStyle, sendsACLHeaders: s3.sendACLHeaders, usesSessionToken: s3.useSessionToken,
            accessKeyID: spec.user ?? "")
        let fileSystem = try await S3FileSystem.connect(
            configuration, id: .connection(spec.id), checkServer: checkServer, needCredential: needCredential)
        return HTTPConnection(fileSystem: fileSystem, refusal: fileSystem.client.loginRefusal) {
            [client = fileSystem.client] in client.invalidate()
        }
    }
}
