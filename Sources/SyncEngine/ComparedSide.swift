import Foundation
import TransferEngine
import VFS

/// One of the two trees. Paths are given by their names below its root.
struct ComparedSide: Sendable {
    /// The one that was given. After a reconnection `connection` has another.
    private let fileSystem: any FileSystem
    let location: Location
    /// Those of the root, once it has been checked.
    private(set) var capabilities: Capabilities?
    /// The same one for both sides if they are on one connection.
    let connection: ComparedConnection

    init(fileSystem: any FileSystem, location: Location, connection: ComparedConnection = ComparedConnection()) {
        self.fileSystem = fileSystem
        self.location = location
        self.connection = connection
    }

    /// Runs one operation on the file system that is connected now.
    private func run<Value: Sendable>(
        _ operation: @Sendable (any FileSystem) async throws -> Value
    ) async throws -> Value {
        try await connection.run(on: fileSystem, operation)
    }

    func path(_ names: [FileName]) throws -> VFSPath {
        try VFSPath(components: location.path.components + names)
    }

    mutating func checkRoot() async throws -> Capabilities {
        let path = location.path
        guard try await run({ try await $0.stat(path, followSymlinks: true) }).kind == .directory else {
            throw VFSError.notADirectory(path)
        }
        let capabilities = try await run { try await $0.capabilities(at: path) }
        self.capabilities = capabilities
        await connection.allow(capabilities.maxConcurrentOperations)
        return capabilities
    }

    /// A local folder can be on another volume than the root. Remote ones are all alike.
    func ignoresCase(in directory: [FileName]) async throws -> Bool {
        if location.fileSystem != .local, let capabilities { return !capabilities.caseSensitive }
        let path = try path(directory)
        return try await !run { try await $0.capabilities(at: path) }.caseSensitive
    }

    /// Fails for a name that would lead out of the directory.
    func list(_ directory: [FileName]) async throws -> [Entry] {
        let path = try path(directory)
        return try await run { fileSystem in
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

    /// Asks `stat` if the listing has only minutes or days.
    func withPreciseTime(_ file: Entry, at names: [FileName]) async throws -> Entry {
        guard let listed = file.modified, listed.isCoarse else { return file }
        let precise = try await stat(names)
        guard precise.kind == file.kind, let modified = precise.modified,
            modified.precision.seconds < listed.precision.seconds
        else { return file }
        return precise
    }

    private func stat(_ names: [FileName]) async throws -> Entry {
        let path = try path(names)
        return try await run { try await $0.stat(path, followSymlinks: false) }
    }

    func checksum(_ names: [FileName], _ algorithm: ChecksumAlgorithm) async throws -> Data {
        let path = try path(names)
        return try await run { try await $0.checksum(path, algorithm: algorithm) }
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

/// What the operations on one connection have in common: how many of them run at a time
/// (`Capabilities.maxConcurrentOperations`), what is done when the server is busy, and the file system after a
/// reconnection.
actor ComparedConnection {
    private let reconnect: (@Sendable () async throws -> any FileSystem)?
    private let retry: RetryPolicy
    private let sleep: @Sendable (Duration) async throws -> Void

    /// One until the capabilities are known.
    private var free = 1
    private var isLimitKnown = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Instead of the one that was given for a side.
    private var replacement: (any FileSystem)?
    private(set) var reconnections = 0
    /// An operation on the file system in use has said so.
    private var isLost = false
    /// Kept when it has failed, so that it is not tried again.
    private var reconnection: Task<any FileSystem, any Error>?

    init(
        reconnect: (@Sendable () async throws -> any FileSystem)? = nil, retry: RetryPolicy = RetryPolicy(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.reconnect = reconnect
        self.retry = retry
        self.sleep = sleep
    }

    /// To be called before anything runs at the same time. The first call counts: two sides on one connection have one
    /// limit.
    func allow(_ operations: Int) {
        guard !isLimitKnown else { return }
        isLimitKnown = true
        free += max(1, operations) - 1
    }

    /// Tries again after a wait when the server is busy or does not answer in time. `given` is used until there has been
    /// a reconnection.
    nonisolated func run<Value: Sendable>(
        on given: any FileSystem, _ operation: @Sendable (any FileSystem) async throws -> Value
    ) async throws -> Value {
        var attempts = 0
        while true {
            do {
                return try await attempt(on: given, operation)
            } catch let error as VFSError where error.isRetryable && !error.meansLostConnection {
                attempts += 1
                guard let delay = retry.delay(after: attempts, error) else { throw error }
                // Others can use the connection meanwhile.
                try await sleep(delay)
            }
        }
    }

    private nonisolated func attempt<Value: Sendable>(
        on given: any FileSystem, _ operation: @Sendable (any FileSystem) async throws -> Value
    ) async throws -> Value {
        // Not cancelled itself: those that hold a place are, and give it back at once.
        let (replacement, reconnections) = await enter()
        do {
            try Task.checkCancellation()
            let value = try await operation(replacement ?? given)
            await leave()
            return value
        } catch {
            // A backend can report a cancelled task as a lost connection.
            if (error as? VFSError)?.meansLostConnection == true, !Task.isCancelled {
                await markLost(after: reconnections)
            }
            await leave()
            throw error
        }
    }

    private func enter() async -> (replacement: (any FileSystem)?, reconnections: Int) {
        if free > 0 {
            free -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        return (replacement, reconnections)
    }

    private func leave() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().resume()
        }
    }

    /// An operation that began before the last reconnection says nothing about the connection in use.
    private func markLost(after reconnections: Int) {
        if reconnections == self.reconnections { isLost = true }
    }

    /// Connects again if an operation has found the connection lost, once for all those that did. Throws `error` if that
    /// is not possible. Cancelling any caller stops it: callers are cancelled only when the whole comparison ends.
    func restore(after error: VFSError) async throws {
        guard isLost else { return }
        guard let reconnect else { throw error }
        let task = reconnection ?? Task { try await reconnect() }
        reconnection = task
        let fileSystem = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        // Another caller can have been here first.
        guard reconnection == task else { return }
        replacement = fileSystem
        reconnections += 1
        isLost = false
        reconnection = nil
    }
}

extension VFSError {
    /// Only another connection can help. Not `cancelled`, as in the queue and the pool: the user stopped a login, and
    /// must not be asked again.
    var meansLostConnection: Bool { self == .connectionLost || concernsConnection && self != .cancelled }
}
