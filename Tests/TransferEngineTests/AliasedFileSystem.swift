import Foundation
import TestSupport
import VFS

/// A second route to a file system in memory: the same entries under another id, under other paths, or both.
///
/// The contract for `rename`, which the tests of conflicts rely on:
/// - **Mount points**: between two of them, or between one and what is outside of all, it throws `unsupported`, as
///   `EXDEV` does, also if both paths lead to one entry. The same goes for `copyWithinFileSystem`. Within one mount
///   point it is passed on.
/// - **Firmlink**: it is passed on also between the two spellings. If they are two names of one entry, it answers as
///   `LocalFS` and rename(2) do: `alreadyExists` without `overwrite`, and success without a change with it. The store
///   alone would report success for both.
/// - **Two connections**: these are two wrappers with two ids over one store, so no rename goes across.
/// - **Hard links**, on every route: for two names that the test has declared to be links of one file it throws
///   `alreadyExists`, with and without `overwrite`.
struct AliasedFileSystem: FileSystem {
    typealias Call = RecordingFileSystem.Call

    /// Paths that start with `prefix` lead to what the store has below `target`. The longest prefix counts, and a
    /// path without one leads to the same path in the store.
    struct Alias: Sendable {
        let prefix: VFSPath
        let target: VFSPath
    }

    enum Route: Sendable, Equatable {
        case mountPoints, firmlink
    }

    let id: FileSystemID
    private let store: InMemoryFileSystem
    private let aliases: [Alias]
    private let route: Route
    /// Pairs of paths in the store.
    var hardLinks: [Set<VFSPath>] = []
    /// Runs before each call is passed on, with the paths that the caller gave.
    var before: @Sendable (Call) async throws -> Void = { _ in }
    /// Runs when a call that was passed on has ended, also if it failed.
    var after: @Sendable (Call) async -> Void = { _ in }

    init(_ store: InMemoryFileSystem, id: FileSystemID? = nil, aliases: [Alias] = [], route: Route = .mountPoints) {
        self.store = store
        self.id = id ?? store.id
        self.aliases = aliases.sorted { $0.prefix.components.count > $1.prefix.components.count }
        self.route = route
    }

    /// A connection to the server that has `store`. `root` is the folder that the connection is locked into.
    static func connection(to store: InMemoryFileSystem, lockedInto root: VFSPath = .root) -> AliasedFileSystem {
        AliasedFileSystem(store, id: .connection(UUID()), aliases: [Alias(prefix: .root, target: root)])
    }

    /// The folder `share` of `store`, mounted at each of `points`.
    static func mounts(of share: VFSPath, in store: InMemoryFileSystem, at points: VFSPath...) -> AliasedFileSystem {
        AliasedFileSystem(store, aliases: points.map { Alias(prefix: $0, target: share) })
    }

    /// The root of `store` a second time below `prefix`, as macOS shows `/Users` also in `/System/Volumes/Data`.
    static func firmlink(at prefix: VFSPath, in store: InMemoryFileSystem) -> AliasedFileSystem {
        AliasedFileSystem(store, aliases: [Alias(prefix: prefix, target: .root)], route: .firmlink)
    }

    // MARK: Paths

    private func alias(of path: VFSPath) -> Alias? {
        aliases.first { path.components.starts(with: $0.prefix.components) }
    }

    /// Where `path` leads in the store.
    private func stored(_ path: VFSPath) throws -> VFSPath {
        guard let alias = alias(of: path) else { return path }
        return try VFSPath(
            components: alias.target.components + path.components.dropFirst(alias.prefix.components.count))
    }

    /// Runs the hook and then `body` with the paths of the store. An error names the path that the caller gave.
    private func pass<Result>(_ call: Call, _ body: ([VFSPath]) async throws -> Result) async throws -> Result {
        try await before(call)
        let paths = try call.paths.map(stored)
        do {
            let result = try await body(paths)
            await after(call)
            return result
        } catch let error as VFSError {
            await after(call)
            throw error.naming(Dictionary(zip(paths, call.paths)) { first, _ in first })
        }
    }

    private func pass<Result>(
        _ operation: RecordingFileSystem.Operation, _ path: VFSPath, _ body: (VFSPath) async throws -> Result
    ) async throws -> Result {
        try await pass(Call(operation: operation, paths: [path])) { try await body($0[0]) }
    }

    private func areOnOneVolume(_ from: VFSPath, _ to: VFSPath) -> Bool {
        route == .firmlink || alias(of: from)?.prefix == alias(of: to)?.prefix
    }

    // MARK: FileSystem

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await pass(.capabilities, path) { try await store.capabilities(at: $0) }
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await pass(.list, directory) {
                        for try await batch in store.list($0) { continuation.yield(batch) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await pass(.stat, path) { try await store.stat($0, followSymlinks: followSymlinks) }
    }

    func makeName(_ display: String) async throws -> FileName {
        try await pass(Call(operation: .makeName, paths: [])) { _ in try await store.makeName(display) }
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await pass(.openRead, path) { try await store.openRead($0, offset: offset) }
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await pass(Call(operation: .openWrite, paths: [path], mode: options.mode)) {
            try await store.openWrite($0[0], options: options)
        }
    }

    func createDirectory(_ path: VFSPath) async throws {
        try await pass(.createDirectory, path) { try await store.createDirectory($0) }
    }

    func remove(_ path: VFSPath) async throws {
        try await pass(.remove, path) { try await store.remove($0) }
    }

    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await pass(Call(operation: .remove, paths: [path], isDirectory: isDirectory)) {
            try await store.remove($0[0], isDirectory: isDirectory)
        }
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await pass(Call(operation: .rename, paths: [from, to], overwrite: overwrite)) { paths in
            guard areOnOneVolume(from, to) else { throw VFSError.unsupported(operation: "rename") }
            if hardLinks.contains(Set(paths)), from != to { throw VFSError.alreadyExists(to) }
            if from != to, paths[0] == paths[1] {
                _ = try await store.stat(paths[0], followSymlinks: false)
                if overwrite { return }
                throw VFSError.alreadyExists(to)
            }
            try await store.rename(paths[0], to: paths[1], overwrite: overwrite)
        }
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await pass(.setAttributes, path) { try await store.setAttributes($0, changes) }
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await pass(Call(operation: .copyWithinFileSystem, paths: [from, to])) {
            guard areOnOneVolume(from, to) else { throw VFSError.unsupported(operation: "copyWithinFileSystem") }
            try await store.copyWithinFileSystem($0[0], to: $0[1], progress: progress)
        }
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await pass(.checksum, path) { try await store.checksum($0, algorithm: algorithm) }
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await pass(.freeSpace, path) { try await store.freeSpace(at: $0) }
    }

    /// The Trash is a folder in the store. Nil if this route does not show it.
    func trash(_ path: VFSPath) async throws -> VFSPath? {
        let alias = alias(of: path)
        guard let trashed = try await pass(.trash, path, { try await store.trash($0) }) else { return nil }
        guard let alias else { return trashed }
        guard trashed.components.starts(with: alias.target.components) else { return nil }
        return try VFSPath(
            components: alias.prefix.components + trashed.components.dropFirst(alias.target.components.count))
    }

    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await pass(Call(operation: .removeMany, paths: paths)) { stored in
            let given = Dictionary(zip(stored, paths)) { first, _ in first }
            let failures = try await store.removeMany(stored)
            return Dictionary(uniqueKeysWithValues: failures.map { (given[$0] ?? $0, $1.naming(given)) })
        }
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await pass(.resumableWriteOffset, path) {
            try await store.resumableWriteOffset($0, uploadID: uploadID)
        }
    }

    func createSymlink(at path: VFSPath, target: String) async throws {
        try await pass(.createSymlink, path) { try await store.createSymlink(at: $0, target: target) }
    }
}

extension VFSError {
    /// The same error with the path of the caller instead of that of the store.
    fileprivate func naming(_ given: [VFSPath: VFSPath]) -> VFSError {
        switch self {
        case .notFound(let path): .notFound(given[path] ?? path)
        case .alreadyExists(let path): .alreadyExists(given[path] ?? path)
        case .permissionDenied(let path): .permissionDenied(given[path] ?? path)
        case .notADirectory(let path): .notADirectory(given[path] ?? path)
        case .isADirectory(let path): .isADirectory(given[path] ?? path)
        case .directoryNotEmpty(let path): .directoryNotEmpty(given[path] ?? path)
        default: self
        }
    }
}
