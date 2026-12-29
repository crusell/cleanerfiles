import Foundation
import VFS

/// One of the two trees. Paths are given by their names below its root.
struct ComparedSide: Sendable {
    let fileSystem: any FileSystem
    let location: Location
    /// Those of the root, once it has been checked.
    private(set) var capabilities: Capabilities?
    /// For the operations that ask a server.
    private var limit = OperationLimit(1)

    init(fileSystem: any FileSystem, location: Location) {
        self.fileSystem = fileSystem
        self.location = location
    }

    func path(_ names: [FileName]) throws -> VFSPath {
        try VFSPath(components: location.path.components + names)
    }

    mutating func checkRoot() async throws -> Capabilities {
        guard try await fileSystem.stat(location.path, followSymlinks: true).kind == .directory else {
            throw VFSError.notADirectory(location.path)
        }
        let capabilities = try await fileSystem.capabilities(at: location.path)
        self.capabilities = capabilities
        limit = OperationLimit(max(1, capabilities.maxConcurrentOperations))
        return capabilities
    }

    /// Both sides are on one connection.
    mutating func shareLimit(with other: ComparedSide) { limit = other.limit }

    /// A local folder can be on another volume than the root. Remote ones are all alike.
    func ignoresCase(in directory: [FileName]) async throws -> Bool {
        if location.fileSystem != .local, let capabilities { return !capabilities.caseSensitive }
        return try await !fileSystem.capabilities(at: path(directory)).caseSensitive
    }

    /// Fails for a name that would lead out of the directory.
    func list(_ directory: [FileName]) async throws -> [Entry] {
        let path = try path(directory)
        return try await limit.run {
            var entries: [Entry] = []
            var indices: [FileName: Int] = [:]
            for try await batch in fileSystem.list(path) {
                for entry in batch {
                    guard entry.name.isPathComponent else { throw VFSError.nameInvalid(entry.name.display) }
                    // An archive that is still being read can list a name again, and the later entry counts.
                    if let index = indices.updateValue(entries.count, forKey: entry.name) {
                        indices[entry.name] = index
                        entries[index] = entry
                    } else {
                        entries.append(entry)
                    }
                }
            }
            // A stream that is cancelled ends without an error.
            try Task.checkCancellation()
            return entries
        }
    }

    /// Not every listing has the targets of its links.
    func withTarget(_ entry: Entry, at names: [FileName]) async throws -> Entry {
        guard entry.kind == .symlink, entry.symlinkTarget == nil else { return entry }
        return Entry(
            name: entry.name, kind: entry.kind, size: entry.size, modified: entry.modified, created: entry.created,
            permissions: entry.permissions, symlinkTarget: try await stat(names).symlinkTarget,
            isHidden: entry.isHidden, backendSpecific: entry.backendSpecific)
    }

    /// The listings of FTP have minutes or days, and `stat` can know more.
    func withPreciseTime(_ file: Entry, at names: [FileName]) async throws -> Entry {
        guard let listed = file.modified, listed.precision == .minute || listed.precision == .day else { return file }
        let precise = try await stat(names)
        guard precise.kind == file.kind, let modified = precise.modified,
            modified.precision.seconds < listed.precision.seconds
        else { return file }
        return precise
    }

    private func stat(_ names: [FileName]) async throws -> Entry {
        try await limit.run { try await fileSystem.stat(path(names), followSymlinks: false) }
    }

    func checksum(_ names: [FileName], _ algorithm: ChecksumAlgorithm) async throws -> Data {
        try await limit.run { try await fileSystem.checksum(path(names), algorithm: algorithm) }
    }
}

extension Entry {
    /// Nil if it is not known: bytes that could not be decoded are all the same character.
    var comparableTarget: [UInt8]? {
        guard let symlinkTarget, !symlinkTarget.unicodeScalars.contains("\u{FFFD}") else { return nil }
        // Two texts that only look the same are different targets.
        return Array(symlinkTarget.utf8)
    }
}

/// Lets only so many operations use a connection at a time (`Capabilities.maxConcurrentOperations`).
private actor OperationLimit {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ limit: Int) { free = limit }

    nonisolated func run<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws -> Value {
        // Not cancelled itself: those that hold a place are, and give it back at once.
        await enter()
        do {
            try Task.checkCancellation()
            let value = try await operation()
            await leave()
            return value
        } catch {
            await leave()
            throw error
        }
    }

    private func enter() async {
        if free > 0 {
            free -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    private func leave() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
