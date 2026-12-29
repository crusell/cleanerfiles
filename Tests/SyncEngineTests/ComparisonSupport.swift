import EngineProtocol
import Foundation
import InMemoryFS
import SyncEngine
import TestSupport
import VFS

/// One side of a comparison: a tree in memory that is read-only during it unless `isWritable` is set, and whose listings
/// can be changed.
struct Side: FileSystem {
    let tree: InMemoryFileSystem
    var capabilities = Capabilities.inMemoryDefault
    var listed: @Sendable (VFSPath, [Entry]) async throws -> [Entry] = { $1 }
    /// The same for `stat`, without that of the roots.
    var described: @Sendable (VFSPath, Entry) async throws -> Entry = { $1 }
    let hashed = Recorder<VFSPath>()
    let asked = Recorder<VFSPath>()
    /// Leaves the view writable, so that a write would be noticed and not only refused.
    var isWritable = false
    /// Every call that changes something, also one that fails.
    let changed = Recorder<String>()
    /// Instead of `capabilities`.
    var capabilitiesAt: (@Sendable (VFSPath) -> Capabilities)?

    init(_ nodes: [TreeNode] = []) async throws {
        tree = InMemoryFileSystem()
        try await TreeBuilder.build(nodes, in: .root, on: tree)
    }

    var id: FileSystemID { tree.id }

    private var view: InMemoryFileSystem {
        var capabilities = capabilities
        if !isWritable { capabilities.readOnly = true }
        return tree.view(capabilities: capabilities)
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        if let capabilitiesAt { return capabilitiesAt(path) }
        return try await view.capabilities(at: path)
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        let batches = view.list(directory)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await batch in batches { continuation.yield(try await listed(directory, batch)) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let entry = try await view.stat(path, followSymlinks: followSymlinks)
        if followSymlinks { return entry }
        asked.append(path)
        return try await described(path, entry)
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        hashed.append(path)
        return try await view.checksum(path, algorithm: algorithm)
    }

    func makeName(_ display: String) async throws -> FileName { try await view.makeName(display) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await view.openRead(path, offset: offset)
    }

    // Every requirement of `FileSystem` that changes something, so that no default implementation passes the recorder by.

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        changed.append("openWrite")
        return try await view.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws {
        changed.append("createDirectory")
        try await view.createDirectory(path)
    }
    func remove(_ path: VFSPath) async throws {
        changed.append("remove")
        try await view.remove(path)
    }
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        changed.append("removeMany")
        return try await view.removeMany(paths)
    }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        changed.append("rename")
        try await view.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        changed.append("setAttributes")
        try await view.setAttributes(path, changes)
    }
    func createSymlink(at path: VFSPath, target: String) async throws {
        changed.append("createSymlink")
        try await view.createSymlink(at: path, target: target)
    }
    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        changed.append("copyWithinFileSystem")
        try await view.copyWithinFileSystem(from, to: to, progress: progress)
    }
    func trash(_ path: VFSPath) async throws -> VFSPath? {
        changed.append("trash")
        return try await view.trash(path)
    }
}

func path(_ names: String...) -> VFSPath {
    try! VFSPath(components: names.map { FileName(raw: Data($0.utf8)) })
}

func time(
    _ seconds: Int64, _ precision: Timestamp.Precision = .second, zoneKnown: Bool = true
) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: precision, zoneKnown: zoneKnown)
}

/// 2023-11-14 22:13:20 UTC.
let noon: Int64 = 1_700_000_000

func file(_ name: String, size: UInt64 = 1, seed: UInt64 = 1, _ modified: Timestamp = time(noon)) -> TreeNode {
    TreeNode(name, .file(size: size, seed: seed), modified: modified)
}

func folder(_ name: String, _ children: [TreeNode] = []) -> TreeNode { TreeNode(name, .directory(children)) }

func link(_ name: String, to target: String) -> TreeNode { TreeNode(name, .symlink(target: target)) }

func compare(
    _ left: some FileSystem, _ right: some FileSystem, by comparison: SyncSpec.Comparison = .sizeAndModified,
    at root: VFSPath = .root, _ mode: SyncSpec.Mode = .oneWay, _ direction: SyncSpec.Direction = .leftToRight,
    exclude: [String] = [], includeHidden: Bool = true, preserveModified: Bool = true,
    progress: @escaping TreeComparison.Progress = { _, _ in }
) async throws -> TreeComparison.Result {
    let spec = SyncSpec(
        left: Location(fileSystem: .local, path: root),
        right: Location(fileSystem: .connection(UUID()), path: root), mode: mode, direction: direction,
        compareBy: comparison, exclude: exclude, includeHidden: includeHidden, preserveModified: preserveModified)
    return try await compare(spec, left, right, progress: progress)
}

func compare(
    _ spec: SyncSpec, _ left: some FileSystem, _ right: some FileSystem,
    progress: @escaping TreeComparison.Progress = { _, _ in }
) async throws -> TreeComparison.Result {
    try await TreeComparison(spec: spec, left: left, right: right)
        .run(id: UUID(), createdAt: Date(timeIntervalSince1970: 0), progress: progress)
}

extension TreeComparison.Result {
    /// The path and the difference of each entry that is not identical.
    var differences: [String] {
        entries.filter { $0.difference != .identical }.map {
            $0.relativePath.map(\.display).joined(separator: "/") + ": " + $0.difference.rawValue
        }
    }
}

/// Small files with names such as those of a camera.
func manyFiles(directories: Int, files: Int) async throws -> InMemoryFileSystem {
    let nodes = (0..<directories).map { directory in
        folder("Folder \(directory)", (0..<files).map { file("IMG_\($0).JPG") })
    }
    return try await Side(nodes).tree
}

extension Entry {
    /// As a listing that knows no more gives it.
    func with(size: UInt64? = nil, modified: Timestamp? = nil, isHidden: Bool = false) -> Entry {
        Entry(name: name, kind: kind, size: size, modified: modified, isHidden: isHidden, backendSpecific: [:])
    }
}
