import SCPBackend
import SFTPBackend
import SSHTransport
import Synchronization
import VFS

/// Makes the links of the SFTP connections, and of legacy SCP.
final class SFTPLinks: Sendable {
    /// For the life of the engine. Not in the link, which goes with a disconnect: a later resume must still know which
    /// partial files have a gap.
    private let gaps = Mutex<[ConnectionID: SFTPGapRecord]>([:])
    /// Also beyond a disconnect, so that the next connection logs in once.
    private let noSFTP = NoSFTPMemory()
    private let makeTransport: @Sendable (ConnectionSpec, SSHTransportSettings, Duration) -> SSHProcessTransport

    init(
        makeTransport: @escaping @Sendable (ConnectionSpec, SSHTransportSettings, Duration) -> SSHProcessTransport =
            SSHLink.transport
    ) {
        self.makeTransport = makeTransport
    }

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
        return SFTPLink(
            spec: spec, options: options, transport: makeTransport(spec, settings, context.keepAlive), gaps: gaps,
            memory: noSFTP)
    }

    /// A `BackendFactory` for a connection of type SCP. Each session probes the server (protocols.md section 5.2).
    func makeLegacyLink(_ spec: ConnectionSpec, _ context: BackendContext) throws -> any BackendLink {
        guard let settings = context.ssh else { throw VFSError.unsupported(operation: "connect") }
        guard case .scp = spec.options else { throw VFSError.nameInvalid(ConnectionField.options.rawValue) }
        let id = spec.id
        return SSHLink(spec: spec, transport: makeTransport(spec, settings, context.keepAlive)) { provider in
            BackendSession(fileSystem: try await SCPFileSystem.open(id: .connection(id), on: provider), close: {})
        }
    }
}
