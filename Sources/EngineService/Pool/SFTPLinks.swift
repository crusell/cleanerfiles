import SFTPBackend
import Synchronization
import VFS

/// Makes the links of the SFTP connections.
final class SFTPLinks: Sendable {
    /// For the life of the engine. Not in the link, which goes with a disconnect: a later resume must still know which
    /// partial files have a gap.
    private let gaps = Mutex<[ConnectionID: SFTPGapRecord]>([:])

    /// A `BackendFactory`.
    func makeLink(_ spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        guard let settings = context.ssh else { throw VFSError.unsupported(operation: "connect") }
        guard case .sftp(let options) = spec.options else {
            throw VFSError.nameInvalid(ConnectionField.options.rawValue)
        }
        let id = spec.id
        let gaps = gaps.withLock { records in
            let record = records[id] ?? SFTPGapRecord()
            records[id] = record
            return record
        }
        return SSHLink(spec: spec, settings: settings) { provider in
            let fileSystem = try await SFTPFileSystem.open(
                id: .connection(id), on: provider, options: options, gaps: gaps)
            return BackendSession(fileSystem: fileSystem, close: { await fileSystem.disconnect() })
        }
    }
}
