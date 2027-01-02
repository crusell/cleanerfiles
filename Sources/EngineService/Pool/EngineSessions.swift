import TransferEngine
import VFS

/// The sessions of the transfer queue: archives come from their pool, everything else from that of the connections.
struct EngineSessions: SessionProvider {
    let pools: ConnectionPools
    let archives: ArchivePool

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        guard case .archive(let container) = fileSystem else { return pools.status(of: fileSystem) }
        return archives.status(of: container)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        guard case .archive(let container) = fileSystem else { return try await pools.browseSession(fileSystem) }
        return try archives.readySession(container)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        guard case .archive(let container) = fileSystem else {
            return try await pools.openTransferSession(fileSystem)
        }
        return TransferSession(fileSystem: try archives.readySession(container), close: {})
    }

    func openSecondTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        guard case .archive = fileSystem else { return try await pools.openSecondTransferSession(fileSystem) }
        return try await openTransferSession(fileSystem)
    }
}
