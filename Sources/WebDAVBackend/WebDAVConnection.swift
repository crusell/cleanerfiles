import Diagnostics
import Foundation
import HTTPTransport
import VFS

/// The file system of one WebDAV connection, which its sessions share, and the end of its URLSession.
public struct WebDAVConnection: Sendable {
    public let fileSystem: any FileSystem
    private let client: WebDAVClient

    /// Returns when `OPTIONS` and `PROPFIND` on the root have succeeded (protocols.md section 8.2). The password is asked
    /// for when the server asks for it. Without `checkServer` the system decides on the certificate.
    public static func open(
        _ spec: ConnectionSpec, checkServer: HTTPTransport.ServerTrustHook?,
        needCredential: @escaping @Sendable (CredentialRequest) async throws -> Secret
    ) async throws -> WebDAVConnection {
        try spec.validate()
        guard let webdav = spec.options.webdav else { throw VFSError.nameInvalid(ConnectionField.options.rawValue) }
        guard let url = URL(string: webdav.url), !webdav.url.isEmpty else {
            throw VFSError.nameInvalid(ConnectionField.url.rawValue)
        }
        let configuration = WebDAVConfiguration(
            url: url, user: spec.user ?? "", authentication: webdav.authentication.configured,
            profile: webdav.profile.configured)
        let fileSystem = try await WebDAVFileSystem.connect(
            configuration, id: .connection(spec.id), checkServer: checkServer, needCredential: needCredential)
        return WebDAVConnection(fileSystem: fileSystem, client: fileSystem.client)
    }

    /// Ends every request that runs. Can be called more than once.
    public func close() { client.invalidate() }
}

extension WebDAVOptions.Authentication {
    fileprivate var configured: WebDAVConfiguration.Authentication {
        switch self {
        case .automatic: .automatic
        case .basic: .basic
        case .digest: .digest
        }
    }
}

extension WebDAVOptions.Profile {
    /// nil: found when connecting.
    fileprivate var configured: WebDAVProfile? {
        switch self {
        case .automatic: nil
        case .generic: .generic
        case .apache: .apache
        case .nginx: .nginx
        case .nextcloud: .nextcloud
        case .owncloud: .ownCloud
        case .sabredav: .sabreDAV
        }
    }
}
