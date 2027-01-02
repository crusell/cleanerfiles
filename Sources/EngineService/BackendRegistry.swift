import LocalFS
import Synchronization
import VFS

/// The file systems that need no connection, and what makes the links of the connections.
final class BackendRegistry: Sendable {
    private struct State {
        var fileSystems: [FileSystemID: any FileSystem]
        var factories: [ConnectionProtocol: BackendFactory]
    }

    private let state: Mutex<State>

    init() {
        let local = LocalFS()
        let ftp = FTPLinks()
        let ssh = SFTPLinks()
        let http = HTTPLinks()
        state = Mutex(
            State(
                fileSystems: [local.id: local],
                factories: [
                    .sftp: ssh.makeLink, .scp: ssh.makeLegacyLink, .ftp: ftp.makeLink, .ftpsExplicit: ftp.makeLink,
                    .ftpsImplicit: ftp.makeLink, .s3: http.makeLink, .webdav: http.makeLink,
                ]))
    }

    /// Replaces a file system with the same id.
    func register(_ fileSystem: any FileSystem) {
        state.withLock { $0.fileSystems[fileSystem.id] = fileSystem }
    }

    /// Replaces the factory of the same protocol.
    func register(_ protocol: ConnectionProtocol, _ factory: @escaping BackendFactory) {
        state.withLock { $0.factories[`protocol`] = factory }
    }

    func has(_ id: FileSystemID) -> Bool { state.withLock { $0.fileSystems[id] != nil } }

    /// Only those that were registered. `Engine.fileSystem` has the connections too.
    func fileSystem(_ id: FileSystemID) throws -> any FileSystem {
        if let fileSystem = state.withLock({ $0.fileSystems[id] }) { return fileSystem }
        throw VFSError.unsupported(operation: "openFileSystem")
    }

    /// Throws for a protocol without a factory, and so for SMB, which macOS mounts (architecture.md section 6).
    func makeLink(for spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        #if DEBUG
            if let link = DebugLink(spec) { return link }
        #endif
        guard let factory = state.withLock({ $0.factories[spec.protocol] }) else {
            throw VFSError.unsupported(operation: "connect")
        }
        return try factory(spec, context)
    }
}
