import Foundation
import Synchronization
import VFS

/// An in-memory file system whose listings are pulled: each batch, the end of the stream included, waits for a release by
/// the test. When the reader asks for batch n, it has taken in batches 1 to n-1. Listings are numbered from 1.
public final class ListingFileSystem: FileSystem {
    private enum Answer: Sendable {
        case next, empty, end
    }

    private struct State {
        var listCount = 0
        var isTrapping = false
        var asked: [Int: Int] = [:]
        var releases: [Int: [Result<Answer, any Error>]] = [:]
        var pulls: [Int: CheckedContinuation<Answer, any Error>] = [:]
        var cancelled: Set<Int> = []
        var lastID = 0
        var waiters: [(id: Int, isMet: @Sendable (State) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []

        mutating func takeMetWaiters() -> [CheckedContinuation<Void, Never>] {
            let all = waiters
            waiters = all.filter { !$0.isMet(self) }
            return all.filter { $0.isMet(self) }.map(\.continuation)
        }
    }

    public let base: InMemoryFileSystem
    /// Listed instead of the folder of `base`.
    private let batches: [[Entry]]?
    private let space: (@Sendable (VFSPath) throws -> UInt64)?
    private let name: (@Sendable (String) throws -> FileName)?
    private let state = Mutex(State())

    /// Lists `batches`, in this order, instead of the folder of `base`. `freeSpace` and `makeName` answer the calls of
    /// that name.
    public init(
        _ base: InMemoryFileSystem, batches: [[Entry]]? = nil,
        freeSpace: (@Sendable (VFSPath) throws -> UInt64)? = nil,
        makeName: (@Sendable (String) throws -> FileName)? = nil
    ) {
        self.base = base
        self.batches = batches
        space = freeSpace
        name = makeName
    }

    // MARK: - What a test does

    public var listCount: Int { state.withLock { $0.listCount } }

    public func release(_ count: Int = 1, ofList list: Int = 1) {
        for _ in 0..<count {
            answer(list, .success(.next))
        }
    }

    /// A batch without entries, ahead of the next one.
    public func releaseEmptyBatch(ofList list: Int = 1) {
        answer(list, .success(.empty))
    }

    /// The next batch is this error instead.
    public func fail(_ error: any Error, list: Int = 1) {
        answer(list, .failure(error))
    }

    public func waitUntilAsked(forBatch batch: Int, ofList list: Int = 1) async {
        await wait { $0.asked[list, default: 0] >= batch }
    }

    /// Returns once the reader of this listing has been cancelled while it waited for a batch.
    public func waitUntilCancelled(list: Int = 1) async {
        await wait { $0.cancelled.contains(list) }
    }

    /// From now on every call of the FileSystem protocol stops the process with a message naming the call.
    public func trapFromNowOn() {
        state.withLock { $0.isTrapping = true }
    }

    private func trapIfAsked(_ call: String = #function) {
        if state.withLock({ $0.isTrapping }) {
            fatalError("ListingFileSystem.\(call) was called after trapFromNowOn()")
        }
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

    /// Also returns when the caller is cancelled.
    private func wait(until isMet: @escaping @Sendable (State) -> Bool) async {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let goesOn = state.withLock { state in
                    // Under the lock, because the handler below finds only a registered waiter.
                    if Task.isCancelled || isMet(state) { return true }
                    state.waiters.append((id, isMet, continuation))
                    return false
                }
                if goesOn {
                    continuation.resume()
                }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume()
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

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        trapIfAsked()
        let list = update { state in
            state.listCount += 1
            return state.listCount
        }
        let batches = Batches(directory, on: base, batches: self.batches)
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

        init(_ directory: VFSPath, on base: InMemoryFileSystem, batches: [[Entry]]?) {
            self.directory = directory
            self.base = base
            remaining = batches
        }

        func next() async throws -> [Entry]? {
            if remaining == nil {
                var batches: [[Entry]] = []
                for try await batch in base.list(directory) {
                    batches.append(batch.map(ListingFileSystem.markPackage))
                }
                remaining = batches
            }
            return remaining?.isEmpty == false ? remaining?.removeFirst() : nil
        }
    }

    /// The wrapped file system has no packages.
    private static func markPackage(_ entry: Entry) -> Entry {
        guard entry.name.display.hasSuffix(".app") else { return entry }
        return Entry(name: entry.name, kind: entry.kind, isHidden: false, backendSpecific: Entry.packageAttribute)
    }

    // MARK: - Everything else

    public var id: FileSystemID {
        trapIfAsked()
        return base.id
    }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        trapIfAsked()
        return try await base.capabilities(at: path)
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        trapIfAsked()
        return Self.markPackage(try await base.stat(path, followSymlinks: followSymlinks))
    }

    public func makeName(_ display: String) async throws -> FileName {
        trapIfAsked()
        return if let name { try name(display) } else { try await base.makeName(display) }
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        trapIfAsked()
        return try await base.openRead(path, offset: offset)
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        trapIfAsked()
        return try await base.openWrite(path, options: options)
    }

    public func createDirectory(_ path: VFSPath) async throws {
        trapIfAsked()
        try await base.createDirectory(path)
    }

    public func remove(_ path: VFSPath) async throws {
        trapIfAsked()
        try await base.remove(path)
    }

    public func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        trapIfAsked()
        try await base.remove(path, isDirectory: isDirectory)
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        trapIfAsked()
        try await base.rename(from, to: to, overwrite: overwrite)
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        trapIfAsked()
        try await base.setAttributes(path, changes)
    }

    // The optional operations are unsupported, as in a backend without them, but for `freeSpace` when the test gives it. They are written out so that they trap.

    public func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        trapIfAsked()
        throw VFSError.unsupported(operation: "copyWithinFileSystem")
    }

    public func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        trapIfAsked()
        throw VFSError.unsupported(operation: "checksum")
    }

    public func freeSpace(at path: VFSPath) async throws -> UInt64 {
        trapIfAsked()
        guard let space else { throw VFSError.unsupported(operation: "freeSpace") }
        return try space(path)
    }

    public func trash(_ path: VFSPath) async throws -> VFSPath? {
        trapIfAsked()
        throw VFSError.unsupported(operation: "trash")
    }

    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        trapIfAsked()
        throw VFSError.unsupported(operation: "removeMany")
    }

    public func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        trapIfAsked()
        throw VFSError.unsupported(operation: "resumableWriteOffset")
    }

    public func createSymlink(at path: VFSPath, target: String) async throws {
        trapIfAsked()
        throw VFSError.unsupported(operation: "createSymlink")
    }
}
