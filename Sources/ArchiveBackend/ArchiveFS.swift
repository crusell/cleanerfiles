import Diagnostics
import Foundation
import Synchronization
import VFS

/// An archive file as a read-only file system.
public final class ArchiveFS: FileSystem {
    /// Asks the app for a password. Every further question in one attempt means that the last answer was wrong.
    public typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    private static let batchSize = 1000

    public let id: FileSystemID
    private let file: VFSPath
    private let indexer: ArchiveIndexer
    private let onBatch: @Sendable () -> Void
    private let queue = ArchiveQueue()
    private let current = Mutex<OpenArchive?>(nil)
    private let passwords: ArchivePassword

    /// `file` is the archive on this Mac: the container, or a copy of one that is on a server. `cache` is the folder
    /// for the indexes.
    public convenience init(
        container: Location, file: VFSPath, cache: URL, needCredential: @escaping NeedCredential
    ) throws {
        try self.init(container: container, file: file, cache: cache, needCredential: needCredential, onBatch: {})
    }

    /// `onBatch` is called on the thread that makes the index, for tests.
    init(
        container: Location, file: VFSPath, cache: URL, needCredential: @escaping NeedCredential,
        onBatch: @escaping @Sendable () -> Void
    ) throws {
        if case .archive = container.fileSystem {
            throw VFSError.unsupported(operation: "open an archive inside an archive")
        }
        id = .archive(container: container)
        self.file = file
        indexer = ArchiveIndexer(cache: IndexCache(directory: cache))
        self.onBatch = onBatch
        passwords = ArchivePassword(
            request: CredentialRequest(
                kind: .archivePassword, fileSystem: id, prompt: container.path.components.last?.display ?? ""),
            ask: needCredential)
    }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: true, trash: false,
            freeSpace: false, maxConcurrentOperations: 1, readOnly: true, limited: false)
    }

    // MARK: - Reading

    /// In the order of the archive. While the index is being built, the entries come as they are found, and a name
    /// can come again: the later entry counts.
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
        let watch = try await open()
        let index = watch.archive.index
        var last: UInt32?
        _ = try await watch.first { _ -> Never? in
            while let items = index.children(of: directory, after: last, limit: Self.batchSize), !items.isEmpty {
                if Task.isCancelled { throw VFSError.cancelled }
                deliver(items.map(\.entry))
                last = items.last?.id
            }
            return nil
        }
        guard let folder = index.item(at: directory, followingLast: true) else { throw VFSError.notFound(directory) }
        guard folder.entry.kind == .directory else { throw VFSError.notADirectory(directory) }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let found = try await open().first { $0.item(at: path, followingLast: followSymlinks) }
        guard let entry = found?.entry else { throw VFSError.notFound(path) }
        // The target of a link has another name, and the root has none.
        let name = path.components.last ?? FileName(raw: Data("/".utf8))
        return Entry(
            name: name, kind: entry.kind, size: entry.size, modified: entry.modified, permissions: entry.permissions,
            symlinkTarget: entry.symlinkTarget, isHidden: name.raw.first == UInt8(ascii: "."),
            backendSpecific: entry.backendSpecific)
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        let watch = try await open()
        // Only the complete index knows which entry with this path is the last.
        _ = try await watch.first { _ -> Never? in nil }
        guard let item = watch.archive.index.item(at: path, followingLast: true) else {
            throw VFSError.notFound(path)
        }
        if item.entry.kind == .directory { throw VFSError.isADirectory(path) }
        guard item.entry.kind == .file, let ordinal = item.ordinal else {
            throw VFSError.unsupported(operation: "openRead")
        }
        return ArchiveSource(
            archive: watch.archive, place: EntryReader.Place(ordinal: ordinal, size: item.entry.size), offset: offset,
            passwords: passwords)
    }

    /// The archive in the state that its file has now.
    private func open() async throws -> OpenArchive.Watch {
        try await queue.run { [self] _ in
            let file = try ArchiveFile(file)
            let key = try file.key()
            return current.withLock { current in
                if let current, current.key == key, let watch = current.watch() { return watch }
                let archive = OpenArchive(file, key)
                current = archive
                // Before the building starts, a new archive cannot have failed.
                let watch = archive.watch()!
                archive.build(with: indexer, onBatch: onBatch)
                return watch
            }
        }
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
