import Foundation
import Synchronization
import TestSupport
import VFS

/// An in-memory file system whose listings are pulled: each batch, the end of the stream included, waits for a release by
/// the test. When the reader asks for batch n, it has taken in batches 1 to n-1. Listings are numbered from 1.
final class ListingFileSystem: FileSystem {
    private enum Answer: Sendable {
        case next, empty, end
    }

    private struct State {
        var listCount = 0
        var asked: [Int: Int] = [:]
        var releases: [Int: [Result<Answer, any Error>]] = [:]
        var pulls: [Int: CheckedContinuation<Answer, any Error>] = [:]
        var cancelled: Set<Int> = []
        var waiters: [(isMet: @Sendable (State) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func takeMetWaiters() -> [CheckedContinuation<Void, Never>] {
            let all = waiters
            waiters = all.filter { !$0.isMet(self) }
            return all.filter { $0.isMet(self) }.map(\.continuation)
        }
    }

    let base: InMemoryFileSystem
    private let state = Mutex(State())

    init(_ base: InMemoryFileSystem) {
        self.base = base
    }

    // MARK: - What a test does

    var listCount: Int { state.withLock { $0.listCount } }

    func release(_ count: Int = 1, ofList list: Int = 1) {
        for _ in 0..<count {
            answer(list, .success(.next))
        }
    }

    /// A batch without entries, ahead of the next one.
    func releaseEmptyBatch(ofList list: Int = 1) {
        answer(list, .success(.empty))
    }

    /// The next batch is this error instead.
    func fail(_ error: any Error, list: Int = 1) {
        answer(list, .failure(error))
    }

    func waitUntilAsked(forBatch batch: Int, ofList list: Int = 1) async {
        await wait { $0.asked[list, default: 0] >= batch }
    }

    /// Returns once the reader of this listing has been cancelled while it waited for a batch.
    func waitUntilCancelled(list: Int = 1) async {
        await wait { $0.cancelled.contains(list) }
    }

    private func answer(_ list: Int, _ result: Result<Answer, any Error>) {
        let pull = state.withLock { state in
            let pull = state.pulls.removeValue(forKey: list)
            if pull == nil {
                state.releases[list, default: []].append(result)
            }
            return pull
        }
        pull?.resume(with: result)
    }

    private func wait(until isMet: @escaping @Sendable (State) -> Bool) async {
        await withCheckedContinuation { continuation in
            let isMetNow = state.withLock { state in
                let isMetNow = isMet(state)
                if !isMetNow {
                    state.waiters.append((isMet, continuation))
                }
                return isMetNow
            }
            if isMetNow {
                continuation.resume()
            }
        }
    }

    /// Changes the state, then wakes the waiters that this satisfies.
    private func update<Value: Sendable>(_ change: (inout State) -> Value) -> Value {
        let (value, waiters) = state.withLock { state in
            let value = change(&state)
            return (value, state.takeMetWaiters())
        }
        for waiter in waiters {
            waiter.resume()
        }
        return value
    }

    // MARK: - Listing

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        let list = update { state in
            state.listCount += 1
            return state.listCount
        }
        let batches = Batches(directory, on: base)
        return AsyncThrowingStream { [self] in
            switch try await waitForRelease(ofList: list) {
            case .next: try await batches.next()
            case .empty: []
            case .end: nil
            }
        }
    }

    /// `end` when the reader was cancelled: the stream then ends as if it were complete.
    private func waitForRelease(ofList list: Int) async throws -> Answer {
        update { $0.asked[list, default: 0] += 1 }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Answer, any Error>? in
                    // Under the lock, because the handler below finds only a registered pull.
                    if Task.isCancelled {
                        return .success(.end)
                    }
                    if state.releases[list, default: []].isEmpty {
                        state.pulls[list] = continuation
                        return nil
                    }
                    return state.releases[list]?.removeFirst()
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            let pull = update { state in
                state.cancelled.insert(list)
                return state.pulls.removeValue(forKey: list)
            }
            pull?.resume(returning: .end)
        }
    }

    /// The batches of one listing of the wrapped file system, read at the first release.
    private actor Batches {
        private let directory: VFSPath
        private let base: InMemoryFileSystem
        private var remaining: [[Entry]]?

        init(_ directory: VFSPath, on base: InMemoryFileSystem) {
            self.directory = directory
            self.base = base
        }

        /// The wrapped file system has no packages.
        private static func markPackage(_ entry: Entry) -> Entry {
            guard entry.name.display.hasSuffix(".app") else { return entry }
            return Entry(name: entry.name, kind: entry.kind, isHidden: false, backendSpecific: Entry.packageAttribute)
        }

        func next() async throws -> [Entry]? {
            if remaining == nil {
                var batches: [[Entry]] = []
                for try await batch in base.list(directory) {
                    batches.append(batch.map(Self.markPackage))
                }
                remaining = batches
            }
            return remaining?.isEmpty == false ? remaining?.removeFirst() : nil
        }
    }

    // MARK: - Everything else

    var id: FileSystemID { base.id }

    func capabilities(at path: VFSPath) async throws -> Capabilities { try await base.capabilities(at: path) }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await base.stat(path, followSymlinks: followSymlinks)
    }

    func makeName(_ display: String) async throws -> FileName { try await base.makeName(display) }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await base.openRead(path, offset: offset)
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await base.openWrite(path, options: options)
    }

    func createDirectory(_ path: VFSPath) async throws { try await base.createDirectory(path) }

    func remove(_ path: VFSPath) async throws { try await base.remove(path) }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await base.rename(from, to: to, overwrite: overwrite)
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await base.setAttributes(path, changes)
    }
}
