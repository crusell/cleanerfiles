import Diagnostics
import Foundation
import Synchronization
import VFS

/// An archive file as a read-only file system. It is one session of the archive, with a reader of its own.
public final class ArchiveFS: FileSystem {
    /// Asks the app for a password. Every further question in one attempt means that the last answer was wrong.
    public typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    private static let batchSize = 1000

    /// What the sessions of one archive share.
    private final class Shared: Sendable {
        let id: FileSystemID
        let passwords: ArchivePassword
        let current = Mutex<OpenArchive?>(nil)
        private let file: VFSPath
        private let indexer: ArchiveIndexer
        private let onBatch: @Sendable () -> Void
        private let onRead: @Sendable (OpenArchive.Role) -> Void
        private let queue = ArchiveQueue()

        init(
            id: FileSystemID, passwords: ArchivePassword, file: VFSPath, indexer: ArchiveIndexer,
            onBatch: @escaping @Sendable () -> Void, onRead: @escaping @Sendable (OpenArchive.Role) -> Void
        ) {
            self.id = id
            self.passwords = passwords
            self.file = file
            self.indexer = indexer
            self.onBatch = onBatch
            self.onRead = onRead
        }

        /// The archive in the state that its file has now.
        func open() async throws -> OpenArchive.Watch {
            try await queue.run { [self] _ in
                let file = try ArchiveFile(file)
                let key = try file.key()
                return current.withLock { current in
                    if let current, current.key == key, let watch = current.watch() { return watch }
                    let archive = OpenArchive(file, key, onRead: onRead)
                    current = archive
                    // Before the building starts, a new archive cannot have failed.
                    let watch = archive.watch()!
                    archive.build(with: indexer, onBatch: onBatch)
                    return watch
                }
            }
        }
    }

    public var id: FileSystemID { shared.id }
    private let shared: Shared
    private let role: OpenArchive.Role

    private init(_ shared: Shared, _ role: OpenArchive.Role) {
        self.shared = shared
        self.role = role
    }

    /// The browse session. `file` is the archive on this Mac: the container, or a copy of one that is on a server.
    /// `cache` is the folder for the indexes.
    public convenience init(
        container: Location, file: VFSPath, cache: URL, needCredential: @escaping NeedCredential
    ) throws {
        try self.init(container: container, file: file, cache: cache, needCredential: needCredential, onBatch: {})
    }

    /// For tests: `onBatch` is called on the thread that makes the index, and `onRead` on the thread of a reader in
    /// each call that reads.
    convenience init(
        container: Location, file: VFSPath, cache: URL, needCredential: @escaping NeedCredential,
        onBatch: @escaping @Sendable () -> Void, onRead: @escaping @Sendable (OpenArchive.Role) -> Void = { _ in }
    ) throws {
        if case .archive = container.fileSystem {
            throw VFSError.unsupported(operation: "open an archive inside an archive")
        }
        let id = FileSystemID.archive(container: container)
        let passwords = ArchivePassword(
            request: CredentialRequest(
                kind: .archivePassword, fileSystem: id, prompt: container.path.components.last?.display ?? ""),
            ask: needCredential)
        self.init(
            Shared(
                id: id, passwords: passwords, file: file, indexer: ArchiveIndexer(cache: IndexCache(directory: cache)),
                onBatch: onBatch, onRead: onRead),
            .browse)
    }

    /// The archive for everyone who needs each name once, such as the transfer queue: the same id, index and password,
    /// and a reader of its own. Every read of the index, `list`, `stat` and `openRead`, waits for the complete index,
    /// because a later entry can replace an earlier one.
    public func transferSession() -> ArchiveFS { ArchiveFS(shared, .transfer) }

    /// How many wait for the index at this moment, for tests.
    var waitingForIndex: Int { shared.current.withLock { $0?.watcherCount ?? 0 } }

    /// What `capabilities(at:)` gives for every path.
    public static let capabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
        sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
        setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: true, trash: false,
        freeSpace: false, maxConcurrentOperations: 1, readOnly: true, limited: false)

    public func capabilities(at path: VFSPath) async throws -> Capabilities { Self.capabilities }

    // MARK: - Reading

    /// In the order of the archive. While the index is being built, a browse session gets the entries as they are
    /// found, and a name can come again: the later entry counts.
    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await list(directory) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func list(_ directory: VFSPath, deliver: ([Entry]) -> Void) async throws {
        var last: UInt32?
        func deliverNew(of index: ArchiveIndex) throws {
            while let items = index.children(of: directory, after: last, limit: Self.batchSize), !items.isEmpty {
                if Task.isCancelled { throw VFSError.cancelled }
                deliver(items.map(\.entry))
                last = items.last?.id
            }
        }
        let index: ArchiveIndex
        switch role {
        case .browse:
            let watch = try await shared.open()
            index = watch.archive.index
            _ = try await watch.first { index -> Never? in
                try deliverNew(of: index)
                return nil
            }
        case .transfer:
            index = try await openComplete().index
            try deliverNew(of: index)
        }
        guard let folder = index.item(at: directory, followingLast: true) else { throw VFSError.notFound(directory) }
        guard folder.entry.kind == .directory else { throw VFSError.notADirectory(directory) }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let found =
            switch role {
            case .browse: try await shared.open().first { $0.item(at: path, followingLast: followSymlinks) }
            case .transfer: try await openComplete().index.item(at: path, followingLast: followSymlinks)
            }
        guard let found else { throw VFSError.notFound(path) }
        return found.entry
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        let archive = try await openComplete()
        guard let item = archive.index.item(at: path, followingLast: true) else { throw VFSError.notFound(path) }
        if item.entry.kind == .directory { throw VFSError.isADirectory(path) }
        guard item.entry.kind == .file, let ordinal = item.ordinal else {
            throw VFSError.unsupported(operation: "openRead")
        }
        return ArchiveSource(
            archive: archive, role: role, place: EntryReader.Place(ordinal: ordinal, size: item.entry.size),
            offset: offset, passwords: shared.passwords)
    }

    /// With the complete index, which alone knows which entry with a path is the last.
    private func openComplete() async throws -> OpenArchive {
        let watch = try await shared.open()
        try await watch.complete()
        return watch.archive
    }

    // MARK: - Writing

    public func makeName(_ display: String) async throws -> FileName { throw VFSError.readOnly }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        throw VFSError.readOnly
    }

    public func createDirectory(_ path: VFSPath) async throws { throw VFSError.readOnly }

    public func remove(_ path: VFSPath) async throws { throw VFSError.readOnly }

    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] { throw VFSError.readOnly }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws { throw VFSError.readOnly }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws { throw VFSError.readOnly }

    public func createSymlink(at path: VFSPath, target: String) async throws { throw VFSError.readOnly }

    public func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        throw VFSError.readOnly
    }

    public func trash(_ path: VFSPath) async throws -> VFSPath? { throw VFSError.readOnly }
}
