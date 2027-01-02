import Diagnostics
import Foundation
import Synchronization
import VFS

/// An archive file in one state: its index, which is built once for all who need it, and its readers.
final class OpenArchive: Sendable {
    /// Who reads. Each has a reader on a thread of its own, so that a long call for one does not hold up the other.
    enum Role { case browse, transfer }

    private final class Reader: Sendable {
        let queue = ArchiveQueue()
        let entries: Mutex<EntryReader>

        init(_ file: ArchiveFile, _ key: IndexCache.Key) { entries = Mutex(EntryReader(file, key)) }
    }

    private enum Phase {
        case building, complete
        case failed(any Error)
    }

    private struct State {
        var phase = Phase.building
        var build: Task<Void, Never>?
        var watchers: [Int: AsyncStream<Void>.Continuation] = [:]
        var nextWatcher = 0

        mutating func end(_ phase: Phase) {
            guard case .building = self.phase else { return }
            self.phase = phase
            for watcher in watchers.values { watcher.finish() }
            watchers = [:]
        }
    }

    let key: IndexCache.Key
    let index = ArchiveIndex()
    private let file: ArchiveFile
    private let buildQueue = ArchiveQueue()
    private let state = Mutex(State())
    private let browseReader: Reader
    private let transferReader: Reader
    private let onRead: @Sendable (Role) -> Void

    /// `onRead` is called in each reading call, for tests.
    init(_ file: ArchiveFile, _ key: IndexCache.Key, onRead: @escaping @Sendable (Role) -> Void = { _ in }) {
        self.file = file
        self.key = key
        self.onRead = onRead
        browseReader = Reader(file, key)
        transferReader = Reader(file, key)
    }

    /// How many wait for the index.
    var watcherCount: Int { state.withLock { $0.watchers.count } }

    /// Starts to fill the index, once.
    @discardableResult
    func build(with indexer: ArchiveIndexer, onBatch: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let build = Task {
            do {
                try await buildQueue.run { [self] isCancelled in
                    let announce = { [self] in
                        state.withLock { state in
                            for watcher in state.watchers.values { watcher.yield() }
                        }
                        onBatch()
                    }
                    try indexer.fill(index, from: file, key, onBatch: announce, isCancelled: isCancelled)
                }
                state.withLock { $0.end(.complete) }
            } catch {
                state.withLock { $0.end(.failed(error)) }
            }
        }
        state.withLock { $0.build = build }
        return build
    }

    /// nil when the index failed: then the archive has to be opened again.
    func watch() -> Watch? {
        state.withLock { state in
            let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            switch state.phase {
            case .failed: return nil
            case .complete: continuation.finish()
            case .building:
                continuation.yield()  // For what is there already.
                state.watchers[state.nextWatcher] = continuation
            }
            defer { state.nextWatcher += 1 }
            return Watch(archive: self, id: state.nextWatcher, changes: changes)
        }
    }

    /// Up to `count` bytes of an entry from an offset, empty at its end.
    func read(
        _ place: EntryReader.Place, as role: Role, at offset: UInt64, upTo count: Int, password: Secret?
    ) async throws -> Data {
        let reader = role == .browse ? browseReader : transferReader
        return try await reader.queue.run { [onRead] isCancelled in
            try reader.entries.withLock {
                onRead(role)
                return try $0.read(place, at: offset, upTo: count, password: password, isCancelled: isCancelled)
            }
        }
    }

    /// Someone who needs the index of an archive, which may still be building.
    struct Watch: Sendable {
        let archive: OpenArchive
        fileprivate let id: Int
        fileprivate let changes: AsyncStream<Void>

        /// Looks in the index each time entries were added, until something is found. nil when the complete index does
        /// not have it. Throws what made the index fail. Used once.
        func first<T>(_ look: (ArchiveIndex) throws -> T?) async throws -> T? {
            defer { archive.leave(id, isCancelled: Task.isCancelled) }
            for await _ in changes {
                if let found = try look(archive.index) { return found }
            }
            if Task.isCancelled { throw VFSError.cancelled }
            // Also after a failure, for what came after the last batch.
            let found = try look(archive.index)
            if found == nil, case .failed(let error) = archive.state.withLock({ $0.phase }) { throw error }
            return found
        }

        /// Waits for the complete index.
        func complete() async throws { _ = try await first { _ -> Never? in nil } }
    }

    /// The building stops when the last one who waited for it was cancelled.
    private func leave(_ id: Int, isCancelled: Bool) {
        state.withLock { state in
            guard state.watchers.removeValue(forKey: id) != nil, isCancelled, state.watchers.isEmpty else { return }
            state.end(.failed(VFSError.cancelled))
            state.build?.cancel()
        }
    }
}
