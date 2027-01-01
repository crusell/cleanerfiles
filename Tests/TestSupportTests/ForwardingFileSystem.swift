import Foundation
import VFS

/// Forwards every operation to `base`. Single operations, the capabilities and the names in path arguments can be
/// changed, which makes the backends that the conformance suite must reject.
struct ForwardingFileSystem: FileSystem {
    let base: any FileSystem
    var changeCapabilities: @Sendable (inout Capabilities) -> Void = { _ in }
    /// The same, for the root alone.
    var changeRootCapabilities: @Sendable (inout Capabilities) -> Void = { _ in }
    /// Applied to each component of every path argument.
    var mapName: @Sendable (FileName) -> FileName = { $0 }
    /// Makes `openWrite`, `createDirectory` and `remove` fail, as a backend that cannot write yet does.
    var refusesWrites = false
    // Overrides; they get mapped paths.
    var listOverride: (@Sendable (_ base: any FileSystem, VFSPath) -> AsyncThrowingStream<[Entry], any Error>)?
    var makeNameOverride: (@Sendable (_ base: any FileSystem, String) async throws -> FileName)?
    var openReadOverride: (@Sendable (_ base: any FileSystem, VFSPath, UInt64) async throws -> any ByteSource)?
    var openWriteOverride: (@Sendable (_ base: any FileSystem, VFSPath, WriteOptions) async throws -> any ByteSink)?
    /// For both forms of `remove`.
    var removeOverride: (@Sendable (_ base: any FileSystem, VFSPath) async throws -> Void)?
    var uploadOffsetOverride: (@Sendable (_ base: any FileSystem, VFSPath, String) async throws -> UInt64?)?
    var renameOverride: (@Sendable (_ base: any FileSystem, VFSPath, VFSPath, Bool) async throws -> Void)?
    var createSymlinkOverride: (@Sendable (_ base: any FileSystem, VFSPath) async throws -> Void)?
    /// Applied to the target of every link that `stat` returns.
    var mapLinkTarget: @Sendable (String) -> String = { $0 }
    var trashOverride: (@Sendable (VFSPath) async throws -> VFSPath?)?

    init(_ base: any FileSystem) {
        self.base = base
    }

    private func mapped(_ path: VFSPath) throws -> VFSPath {
        try VFSPath(components: path.components.map(mapName))
    }

    var id: FileSystemID { base.id }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        var result = try await base.capabilities(at: mapped(path))
        changeCapabilities(&result)
        if path.components.isEmpty { changeRootCapabilities(&result) }
        return result
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        do {
            if let listOverride { return listOverride(base, try mapped(directory)) }
            return base.list(try mapped(directory))
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let entry = try await base.stat(mapped(path), followSymlinks: followSymlinks)
        guard let target = entry.symlinkTarget else { return entry }
        return Entry(
            name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified,
            created: entry.created, permissions: entry.permissions, symlinkTarget: mapLinkTarget(target),
            isHidden: entry.isHidden, backendSpecific: entry.backendSpecific)
    }

    func makeName(_ display: String) async throws -> FileName {
        if let makeNameOverride { return try await makeNameOverride(base, display) }
        return try await base.makeName(display)
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        if let openReadOverride { return try await openReadOverride(base, mapped(path), offset) }
        return try await base.openRead(mapped(path), offset: offset)
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        if refusesWrites { throw VFSError.unsupported(operation: "openWrite") }
        if let openWriteOverride { return try await openWriteOverride(base, mapped(path), options) }
        return try await base.openWrite(mapped(path), options: options)
    }

    func createDirectory(_ path: VFSPath) async throws {
        if refusesWrites { throw VFSError.unsupported(operation: "createDirectory") }
        try await base.createDirectory(mapped(path))
    }

    func remove(_ path: VFSPath) async throws {
        if refusesWrites { throw VFSError.unsupported(operation: "remove") }
        if let removeOverride { return try await removeOverride(base, mapped(path)) }
        try await base.remove(mapped(path))
    }

    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        if refusesWrites { throw VFSError.unsupported(operation: "remove") }
        if let removeOverride { return try await removeOverride(base, mapped(path)) }
        try await base.remove(mapped(path), isDirectory: isDirectory)
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        if let renameOverride { return try await renameOverride(base, mapped(from), mapped(to), overwrite) }
        try await base.rename(mapped(from), to: mapped(to), overwrite: overwrite)
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await base.setAttributes(mapped(path), changes)
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await base.copyWithinFileSystem(mapped(from), to: mapped(to), progress: progress)
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await base.checksum(mapped(path), algorithm: algorithm)
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await base.freeSpace(at: mapped(path))
    }

    func trash(_ path: VFSPath) async throws -> VFSPath? {
        if let trashOverride { return try await trashOverride(mapped(path)) }
        return try await base.trash(mapped(path))
    }

    /// The failures are by the caller's paths.
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        let targets = try paths.map { (try mapped($0), $0) }
        let failures = try await base.removeMany(targets.map(\.0))
        let callers = Dictionary(targets) { first, _ in first }
        return Dictionary(failures.map { (callers[$0.key] ?? $0.key, $0.value) }) { first, _ in first }
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        if let uploadOffsetOverride { return try await uploadOffsetOverride(base, mapped(path), uploadID) }
        return try await base.resumableWriteOffset(mapped(path), uploadID: uploadID)
    }

    func createSymlink(at path: VFSPath, target: String) async throws {
        if let createSymlinkOverride { return try await createSymlinkOverride(base, mapped(path)) }
        try await base.createSymlink(at: mapped(path), target: target)
    }
}
