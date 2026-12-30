import TransferEngine
import VFS

/// The sessions of the transfer queue until the pool comes (M3-T10): the local file system is always there, and no
/// other one is. A job that names another one waits.
struct JobSessions: SessionProvider {
    private let backends: BackendRegistry

    init(backends: BackendRegistry) {
        self.backends = backends
    }

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        let isLocal = fileSystem == .local
        return SessionStatus(
            isConnected: isLocal, transferSlots: nil, canResumeRead: isLocal, canResumeWrite: isLocal,
            canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        guard fileSystem == .local else { throw VFSError.connectionLost }
        return try backends.fileSystem(.local)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        TransferSession(fileSystem: try await browseSession(fileSystem), close: {})
    }
}
