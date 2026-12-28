import Foundation
import VFS

/// Files whose content is computed from a seed and the offset, and writes that are hashed and counted without
/// being stored (`testing.md` section 4.1). Only a flat root directory exists.
public struct SyntheticFileSystem: FileSystem {
    public struct Written: Sendable {
        public let byteCount: UInt64
        public let sha256: Data
    }

    private static let listBatchSize = 500

    public let id: FileSystemID
    private let files: [FileName: UInt64]
    private let content: SeededContent
    private let writes = Writes()

    /// Serves these files in the root directory; content = SeededContent(seed: seed).
    public init(id: FileSystemID = .local, files: [FileName: UInt64], seed: UInt64) {
        self.id = id
        self.files = files
        content = SeededContent(seed: seed)
    }

    /// What a finished write to this path received; nil if there was none.
    public func written(_ path: VFSPath) async -> Written? {
        guard path.components.count == 1 else { return nil }
        return await writes.files[path.components[0]]
    }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        // A write appears only on finish(), and there is no rename to publish it with.
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: true, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
            freeSpace: false, maxConcurrentOperations: 8, readOnly: false, limited: false)
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard directory == .root else {
                    let isFile = await size(directory) != nil
                    continuation.finish(
                        throwing: isFile ? VFSError.notADirectory(directory) : VFSError.notFound(directory))
                    return
                }
                let written = await writes.files.mapValues(\.byteCount)
                // In batches, so that a large directory starts to arrive at once. The stream buffers without a limit:
                // a slow reader does not slow this down.
                var batch: [Entry] = []
                for sizes in [files, written.filter { files[$0.key] == nil }] {
                    for (name, size) in sizes {
                        batch.append(Self.entry(name, size: written[name] ?? size))
                        guard batch.count == Self.listBatchSize else { continue }
                        continuation.yield(batch)
                        batch = []
                        if Task.isCancelled { return }
                    }
                }
                if !batch.isEmpty { continuation.yield(batch) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        if path == .root {
            return Entry(
                name: FileName(raw: Data("/".utf8)), kind: .directory, isHidden: false, backendSpecific: [:])
        }
        guard let size = await size(path) else { throw VFSError.notFound(path) }
        return Self.entry(path.components[0], size: size)
    }

    public func makeName(_ display: String) async throws -> FileName {
        let name = FileName(raw: Data(display.utf8))
        // The path initialiser holds the rules for a component.
        _ = try VFSPath(components: [name])
        return name
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        if path == .root { throw VFSError.isADirectory(path) }
        guard let size = await size(path) else { throw VFSError.notFound(path) }
        if await written(path) != nil { throw VFSError.unsupported(operation: "openRead") }
        return Source(content: content, size: size, offset: offset)
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        if path == .root { throw VFSError.isADirectory(path) }
        guard path.components.count == 1 else { throw VFSError.notFound(path) }
        switch options.mode {
        case .create:
            if await size(path) != nil { throw VFSError.alreadyExists(path) }
        case .truncate: break
        case .resume: throw VFSError.unsupported(operation: "resume")
        }
        return Sink(writes: writes, name: path.components[0])
    }

    public func createDirectory(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "createDirectory")
    }

    public func remove(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "remove")
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        throw VFSError.unsupported(operation: "rename")
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        throw VFSError.unsupported(operation: "setAttributes")
    }

    /// The size of the file at `path`, seeded or written.
    private func size(_ path: VFSPath) async -> UInt64? {
        guard path.components.count == 1 else { return nil }
        if let written = await written(path) { return written.byteCount }
        return files[path.components[0]]
    }

    private static func entry(_ name: FileName, size: UInt64) -> Entry {
        Entry(name: name, kind: .file, size: size, isHidden: false, backendSpecific: [:])
    }

    private actor Writes {
        var files: [FileName: Written] = [:]

        func record(_ name: FileName, _ written: Written) {
            files[name] = written
        }
    }

    private actor Source: ByteSource {
        private let content: SeededContent
        private let size: UInt64
        private var offset: UInt64

        init(content: SeededContent, size: UInt64, offset: UInt64) {
            self.content = content
            self.size = size
            self.offset = min(offset, size)
        }

        func read(upTo count: Int) async throws -> Data? {
            if Task.isCancelled { throw VFSError.cancelled }
            guard offset < size else { return nil }
            let data = content.bytes(at: offset, count: Int(min(UInt64(count), size - offset)))
            offset += UInt64(data.count)
            return data
        }

        func close() async {
            offset = size
        }
    }

    private actor Sink: ByteSink {
        private let writes: Writes
        private let name: FileName
        private var digest = Digest(.sha256)
        private var byteCount: UInt64 = 0

        init(writes: Writes, name: FileName) {
            self.writes = writes
            self.name = name
        }

        func write(_ data: Data) async throws {
            if Task.isCancelled { throw VFSError.cancelled }
            digest.update(data)
            byteCount += UInt64(data.count)
        }

        func finish() async throws {
            await writes.record(name, Written(byteCount: byteCount, sha256: digest.finalize()))
        }

        func abort() async {}
    }
}
