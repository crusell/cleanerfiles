import Diagnostics
import Foundation
import HTTPTransport
import VFS

/// The file system of one S3 connection, which its sessions share, and the end of its URLSession.
public struct S3Connection: Sendable {
    public let fileSystem: any FileSystem
    private let client: S3Client

    /// Asks for the secret key, and for the session token when the connection uses one, and returns when one signed
    /// request has succeeded (protocols.md section 7.2). Without `checkServer` the system decides on the certificate.
    public static func open(
        _ spec: ConnectionSpec, checkServer: HTTPTransport.ServerTrustHook?,
        needCredential: @escaping @Sendable (CredentialRequest) async throws -> Secret
    ) async throws -> S3Connection {
        try spec.validate()
        guard let s3 = spec.options.s3 else { throw VFSError.nameInvalid(ConnectionField.options.rawValue) }
        guard let endpoint = URL(string: s3.effectiveEndpoint), !s3.effectiveEndpoint.isEmpty else {
            throw VFSError.nameInvalid(ConnectionField.endpoint.rawValue)
        }
        let configuration = S3Configuration(
            endpoint: endpoint, region: s3.region, bucket: s3.bucket.isEmpty ? nil : s3.bucket,
            usesPathStyle: s3.pathStyle, sendsACLHeaders: s3.sendACLHeaders, usesSessionToken: s3.useSessionToken,
            accessKeyID: spec.user ?? "")
        let fileSystem = try await S3FileSystem.connect(
            configuration, id: .connection(spec.id), checkServer: checkServer, needCredential: needCredential)
        return S3Connection(fileSystem: fileSystem, client: fileSystem.client)
    }

    /// Ends every request that runs. Can be called more than once.
    public func close() { client.invalidate() }
}
