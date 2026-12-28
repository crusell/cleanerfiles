import Diagnostics
import Foundation
import Synchronization
import VFS

/// An archive file in one state: its index, which is built once for all who need it, and its reader.
final class OpenArchive: Sendable {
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
    private let queue = ArchiveQueue()
    private let state = Mutex(State())
    private let reader: Mutex<EntryReader>

    init(_ file: ArchiveFile, _ key: IndexCache.Key) {
        self.file = file
        self.key = key
        reader = Mutex(EntryReader(file, key))
    }

    /// Starts to fill the index, once.
    @discardableResult
    func build(with indexer: ArchiveIndexer, onBatch: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let build = Task {
            do {
                try await queue.run { [self] isCancelled in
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
    func read(_ place: EntryReader.Place, at offset: UInt64, upTo count: Int, password: Secret?) async throws -> Data {
        try await queue.run { [self] isCancelled in
            try reader.withLock {
                try $0.read(place, at: offset, upTo: count, password: password, isCancelled: isCancelled)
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
            if case .failed(let error) = archive.state.withLock({ $0.phase }) { throw error }
            return try look(archive.index)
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
