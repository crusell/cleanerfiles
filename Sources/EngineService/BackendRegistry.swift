import LocalFS
import Synchronization
import VFS

/// The file systems that requests can name.
final class BackendRegistry: Sendable {
    private let fileSystems: Mutex<[FileSystemID: any FileSystem]>

    init() {
        let local = LocalFS()
        fileSystems = Mutex([local.id: local])
    }

    /// Replaces a file system with the same id.
    func register(_ fileSystem: any FileSystem) {
        fileSystems.withLock { $0[fileSystem.id] = fileSystem }
    }

    /// For the end of a `connect`. `disconnect` cancels it and then unregisters, so with the check inside the lock a
    /// connection that was dropped cannot stay open.
    func registerUnlessCancelled(_ fileSystem: any FileSystem) throws {
        try fileSystems.withLock {
            try Task.checkCancellation()
            $0[fileSystem.id] = fileSystem
        }
    }

    func unregister(_ id: FileSystemID) {
        fileSystems.withLock { $0[id] = nil }
    }

    /// Throws `connectionLost` for a connection that is not open, also when a restart of the engine closed it.
    func fileSystem(_ id: FileSystemID) throws -> any FileSystem {
        if let fileSystem = fileSystems.withLock({ $0[id] }) { return fileSystem }
        if case .connection = id { throw VFSError.connectionLost }
        throw VFSError.unsupported(operation: "openFileSystem")
    }

    func connect(_ spec: ConnectionSpec, prompts: PromptBroker) async throws {
        #if DEBUG
            if let fileSystem = try await debugFileSystem(for: spec, prompts: prompts) {
                return try registerUnlessCancelled(fileSystem)
            }
        #endif
        throw VFSError.unsupported(operation: "connect")
    }
}
