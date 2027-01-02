import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend

/// A new session over plain FTP, as the test user.
func connectToFTP(_ server: TestServer, id: FileSystemID = .connection(UUID())) async throws -> FTPFileSystem {
    let address = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
    let port = try #require(UInt16(address[1]))
    var spec = ConnectionSpec(protocol: .ftp, host: String(address[0]))
    spec.port = port
    let user = try #require(TestEndpoints.user)
    spec.user = user
    let password = try #require(TestEndpoints.password)
    let session = try await FTPSession.connect(
        to: spec, makeTLSConfiguration: { throw VFSError.unsupported(operation: "TLS") },
        needCredential: { _ in Secret(bytes: password.utf8) })
    return FTPFileSystem(id: id, session: session)
}

extension FTPFileSystem {
    /// Each transfer gets a session of its own on `server`, which is the one of this session.
    func side(on server: TestServer) -> TransferSide {
        TransferSide(
            files: self,
            status: SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) { [id] in
            let session = try await connectToFTP(server, id: id)
            return TransferSession(fileSystem: session) { await session.disconnect() }
        }
    }

    /// In the scratch folder of the test user.
    func scratch(_ name: String) throws -> VFSPath {
        let home = try #require(session.home).split(separator: UInt8(ascii: "/"))
        return try VFSPath(components: home.map { FileName(raw: Data($0)) }).appending("scratch").appending(name)
    }
}
