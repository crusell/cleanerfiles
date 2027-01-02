import ArchiveBackend
import EngineProtocol
import Foundation
import LocalFS
import Synchronization
import TransferEngine
import VFS

/// The open archives, by the file that each is in (protocols.md sections 9.2 and 9.4). An archive on a server is opened
/// over its copy in the cache.
///
/// Only the requests of the app and the background opener fetch a copy. The opener does it for the active jobs, because
/// what a run waits for may not need a slot itself. The rest answers at once from what is open.
///
/// Lock order: whoever calls this may hold a lock, `turn`, `state`. Nothing is called under `state`.
final class ArchivePool: Sendable {
    /// What the pool needs of the engine, which holds it.
    struct Surroundings: Sendable {
        /// The file of an archive on its server. Follows links.
        var stat: @Sendable (Location) async throws -> Entry = { _ in throw VFSError.cancelled }
        /// Its copy, from the cache if the server still has the same file.
        var fetch: @Sendable (Location) async throws -> CachedFile = { _ in throw VFSError.cancelled }
        /// Answers at once with what the active jobs name.
        var jobFileSystems: @Sendable () -> Set<FileSystemID> = { [] }
        /// Is called after every change of `isReady`.
        var statusChanged: @Sendable () -> Void = {}
    }

    /// Besides those that active jobs name. An index can take hundreds of MB.
    private static let keptArchives = 4

    private struct Archive {
        /// The browse session.
        let files: ArchiveFS
        /// Nil for an archive on this Mac.
        var copy: CachedFile?
        var lastUse = 0
    }

    private struct Opening {
        let id: Int
        let task: Task<Void, Never>
        /// The requests that wait for it.
        var waiting: [Int: Promise<ArchiveFS>] = [:]
    }

    private struct Container {
        var archive: Archive?
        /// Also of an archive that is open, when its file has changed on the server.
        var opening: Opening?
        /// What every item gets. Only while an active job names the archive.
        var failure: VFSError?
        /// The opener has failed once with an error that can pass.
        var hasFailedOnce = false
        var nextAttempt: Task<Void, Never>?

        var isReady: Bool { failure != nil || archive != nil && opening == nil }
        var needsOpening: Bool { archive == nil && opening == nil && failure == nil && nextAttempt == nil }
        var isEmpty: Bool { needsOpening && !hasFailedOnce }

        mutating func forgetFailure() {
            failure = nil
            hasFailedOnce = false
            nextAttempt?.cancel()
            nextAttempt = nil
        }

        /// The archive goes too: its copy may be half replaced.
        mutating func endOpening() -> Opening? {
            defer { (archive, opening) = (nil, nil) }
            return opening
        }
    }

    private struct State {
        var surroundings = Surroundings()
        var containers: [Location: Container] = [:]
        /// Those that active jobs named at the last look.
        var named: Set<Location> = []
        /// The connections of `named`, as they were at the last look.
        var connected: [FileSystemID: Bool] = [:]
        /// The apps that have said hello, the last one at the end.
        var apps: [(session: ObjectIdentifier, prompts: PromptBroker)] = []
        var isShutDown = false
        var lastNumber = 0

        mutating func nextNumber() -> Int {
            lastNumber += 1
            return lastNumber
        }
    }

    private let clock: EngineClock
    private let indexDirectory: @Sendable () -> URL?
    private let isConnected: @Sendable (FileSystemID) -> Bool
    private let state = Mutex(State())
    /// Held from the reading of the jobs and the connections until that is stored, so that nothing older replaces it.
    private let turn = Mutex(())

    /// `isConnected` answers at once for the file system of a container. `indexDirectory` is nil before the first
    /// `hello`.
    init(
        clock: EngineClock, indexDirectory: @escaping @Sendable () -> URL?,
        isConnected: @escaping @Sendable (FileSystemID) -> Bool
    ) {
        self.clock = clock
        self.indexDirectory = indexDirectory
        self.isConnected = isConnected
    }

    /// Set once, by `Engine`.
    func observe(_ surroundings: Surroundings) { state.withLock { $0.surroundings = surroundings } }

    private var surroundings: Surroundings { state.withLock { $0.surroundings } }

    // MARK: Sessions of the app

    /// A `hello`. Also allows openings again after `beginShutdown`.
    func begin(session: ObjectIdentifier, prompts: PromptBroker) {
        state.withLock { state in
            state.apps.removeAll { $0.session == session }
            state.apps.append((session, prompts))
            state.isShutDown = false
        }
    }

    func detach(session: ObjectIdentifier) {
        state.withLock { $0.apps.removeAll { $0.session == session } }
    }

    /// Refuses new openings and ends those under way. The result waits for their end.
    func beginShutdown() -> @Sendable () async -> Void {
        let openings = state.withLock { state in
            state.isShutDown = true
            return state.containers.keys.compactMap { container -> Opening? in
                state.containers[container]?.forgetFailure()
                guard state.containers[container]?.opening != nil else { return nil }
                return state.containers[container]?.endOpening()
            }
        }
        for opening in openings { Self.end(opening) }
        return { for opening in openings { await opening.task.value } }
    }

    private static func end(_ opening: Opening) {
        opening.task.cancel()
        for waiting in opening.waiting.values { waiting.resolve(.failure(.cancelled)) }
    }

    // MARK: Requests

    /// For the listings and single entries that the app shows. `looksAtServer`: an archive that is open is fetched again
    /// if its file on the server has another size or date. Not for every request, because a job or a look at many
    /// entries must not ask the server for each.
    func browseSession(_ container: Location, looksAtServer: Bool) async throws -> ArchiveFS {
        switch container.fileSystem {
        case .archive: throw Self.isNested
        case .local: return try openLocal(container)
        case .connection: break
        }
        guard let archive = openArchive(container) else { return try await open(container) }
        guard looksAtServer else { return archive.files }
        let entry = try await surroundings.stat(container)
        let snapshot = Snapshot(size: entry.size, modified: entry.modified, etag: nil)
        // Another request can have fetched it meanwhile.
        let current = openArchive(container)
        if let current, entry.kind == .file, current.copy?.snapshot == snapshot { return current.files }
        return try await open(container, insteadOf: current?.copy)
    }

    /// For everything that plans or counts, and so needs each name once.
    func transferSession(_ container: Location) async throws -> ArchiveFS {
        try await browseSession(container, looksAtServer: false).transferSession()
    }

    /// The copy has been removed from the cache. A job that names the archive gets another one.
    func close(_ container: Location) {
        let archive = state.withLock { $0.containers[container]?.archive.take() }
        guard archive != nil else { return }
        update()
        surroundings.statusChanged()
    }

    /// How many requests wait for an opening at this moment, for tests.
    var waitingRequests: Int {
        state.withLock { $0.containers.values.reduce(0) { $0 + ($1.opening?.waiting.count ?? 0) } }
    }

    // MARK: The transfer queue

    func status(of container: Location) -> SessionStatus {
        let capabilities = ArchiveFS.capabilities
        return SessionStatus(
            isConnected: isReady(container), transferSlots: capabilities.maxConcurrentOperations,
            canResumeRead: capabilities.resumeRead, canResumeWrite: capabilities.resumeWrite,
            canRemoveMany: capabilities.bulkRemove, doesOneThingAtATime: capabilities.doesOneThingAtATime)
    }

    /// Whether `readySession` has an answer. Also an error is one: an item that gets it ends, and does not wait for ever.
    private func isReady(_ container: Location) -> Bool {
        switch container.fileSystem {
        case .local, .archive: true
        case .connection: state.withLock { $0.containers[container]?.isReady ?? false }
        }
    }

    /// Does not fetch and does not wait: that would take a slot from the download that it waits for.
    func readySession(_ container: Location) throws -> ArchiveFS {
        switch container.fileSystem {
        case .archive: throw Self.isNested
        case .local: return try openLocal(container).transferSession()
        case .connection: break
        }
        if let failure = state.withLock({ $0.containers[container]?.failure }) { throw failure }
        guard let archive = openArchive(container) else { throw VFSError.connectionLost }
        return archive.files.transferSession()
    }

    // MARK: Opening

    private static let isNested = VFSError.unsupported(operation: "open an archive inside an archive")

    private func openLocal(_ container: Location) throws -> ArchiveFS {
        if let archive = openArchive(container) { return archive.files }
        let new = try makeArchive(container, file: container.path)
        let files = state.withLock { state in
            if let other = state.containers[container]?.archive { return other.files }
            state.containers[container, default: Container()].archive = Archive(
                files: new, lastUse: state.nextNumber())
            return new
        }
        update()
        return files
    }

    private func makeArchive(_ container: Location, file: VFSPath) throws -> ArchiveFS {
        guard let directory = indexDirectory() else { throw VFSError.unsupported(operation: "openFileSystem") }
        return try ArchiveFS(container: container, file: file, cache: directory) { [weak self] request in
            guard let prompts = self?.state.withLock({ $0.apps.last?.prompts }) else { throw VFSError.cancelled }
            return try await prompts.needCredential(request)
        }
    }

    /// Nil if it has to be opened first, or is being fetched again. Counts as a use.
    private func openArchive(_ container: Location) -> Archive? {
        let archive: Archive? = state.withLock { state in
            guard state.containers[container]?.opening == nil, state.containers[container]?.archive != nil
            else { return nil }
            let number = state.nextNumber()
            state.containers[container]?.archive?.lastUse = number
            return state.containers[container]?.archive
        }
        // The system may empty a caches directory at any time.
        guard let copy = archive?.copy, !FileManager.default.fileExists(atPath: copy.path) else { return archive }
        close(container)
        return nil
    }

    /// Waits for the opening of an archive on a server, which begins now unless it is under way. One that is open by now
    /// with another copy than `old` will do.
    private func open(_ container: Location, insteadOf old: CachedFile? = nil) async throws -> ArchiveFS {
        let waiting = Promise<ArchiveFS>()
        let (number, closes) = state.withLock { state in
            let number = state.nextNumber()
            if state.isShutDown {
                waiting.resolve(.failure(.cancelled))
                return (number, false)
            }
            var closes = false
            if state.containers[container]?.opening == nil {
                if let archive = state.containers[container]?.archive {
                    if archive.copy != old {
                        waiting.resolve(.success(archive.files))
                        return (number, false)
                    }
                    closes = true
                }
                if state.containers[container]?.failure != nil {
                    state.containers[container]?.forgetFailure()
                    closes = true
                }
                beginOpening(container, in: &state)
            }
            state.containers[container]?.opening?.waiting[number] = waiting
            return (number, closes)
        }
        if closes { surroundings.statusChanged() }
        return try await withTaskCancellationHandler {
            try await waiting.value()
        } onCancel: {
            stopWaiting(number, for: container)
        }
    }

    /// The opening ends with the last one who waits for it.
    private func stopWaiting(_ number: Int, for container: Location) {
        let (waiting, opening) = state.withLock { state -> (Promise<ArchiveFS>?, Opening?) in
            let waiting = state.containers[container]?.opening?.waiting.removeValue(forKey: number)
            guard waiting != nil, state.containers[container]?.opening?.waiting.isEmpty == true,
                !state.named.contains(container)
            else { return (waiting, nil) }
            defer { if state.containers[container]?.isEmpty == true { state.containers[container] = nil } }
            return (waiting, state.containers[container]?.endOpening())
        }
        waiting?.resolve(.failure(.cancelled))
        if let opening { Self.end(opening) }
    }

    /// Nothing may be under way for the container.
    private func beginOpening(_ container: Location, in state: inout State) {
        let id = state.nextNumber()
        var entry = state.containers[container] ?? Container()
        entry.nextAttempt?.cancel()
        entry.nextAttempt = nil
        entry.opening = Opening(id: id, task: Task { await fetch(container, as: id) })
        state.containers[container] = entry
    }

    private func fetch(_ container: Location, as id: Int) async {
        let result: Result<(files: ArchiveFS, copy: CachedFile), VFSError>
        do {
            let copy = try await surroundings.fetch(container)
            result = .success((try makeArchive(container, file: vfsPath(Array(copy.path.utf8))), copy))
        } catch VFSError.cancelled where !Task.isCancelled && !isConnected(container.fileSystem) {
            // The user has disconnected, which is no `cancelled` for those who did not ask for it.
            result = .failure(.connectionLost)
        } catch {
            result = .failure(VFSError(error, of: "fetch of an archive"))
        }
        ended(container, id, result)
    }

    private func ended(
        _ container: Location, _ id: Int, _ result: Result<(files: ArchiveFS, copy: CachedFile), VFSError>
    ) {
        let isConnected = isConnected(container.fileSystem)
        let waiting = state.withLock { state -> [(Promise<ArchiveFS>, Result<ArchiveFS, VFSError>)]? in
            guard var entry = state.containers[container], let opening = entry.opening, opening.id == id
            else { return nil }
            entry.opening = nil
            let answer: Result<ArchiveFS, VFSError>
            switch result {
            case .success(let new):
                // The copy is at the same place, and the archive notices the change. So the password stays.
                let files = entry.archive?.files ?? new.files
                entry.archive = Archive(files: files, copy: new.copy, lastUse: state.nextNumber())
                entry.forgetFailure()
                answer = .success(files)
            case .failure(let error):
                // Nobody knows whether the old copy is still there.
                entry.archive = nil
                if state.named.contains(container) { note(error, of: container, isConnected, in: &entry) }
                answer = .failure(error)
            }
            state.containers[container] = entry.isEmpty ? nil : entry
            return opening.waiting.values.map { ($0, answer) }
        }
        guard let waiting else { return }
        for (promise, answer) in waiting { promise.resolve(answer) }
        // Also because the connection can have come back before this was noted.
        update()
        surroundings.statusChanged()
    }

    /// What a failure means for the jobs. They all get the same error, and the server is asked at most twice: the
    /// number of requests must not grow with the number of items.
    private func note(
        _ error: VFSError, of container: Location, _ isConnected: Bool, in entry: inout Container
    ) {
        if error.isInterruption, error != .cancelled, !isConnected {
            // The jobs wait for the connection.
            entry.forgetFailure()
        } else if error.isRetryable, !entry.hasFailedOnce, let delay = RetryPolicy().delay(after: 1, error) {
            entry.hasFailedOnce = true
            entry.nextAttempt = Task { [weak self, clock] in
                guard (try? await clock.sleep(delay)) != nil else { return }
                self?.endDelay(of: container)
            }
        } else {
            entry.failure = error
        }
    }

    private func endDelay(of container: Location) {
        state.withLock { state in
            // A cancelled one may have been replaced.
            if !Task.isCancelled { state.containers[container]?.nextAttempt = nil }
        }
        update()
    }

    // MARK: The background opener

    /// What `jobFileSystems` answers, or the status of a connection, has changed. Reads both anew. Returns at once.
    ///
    /// Opens the archives that active jobs name, as far as their connections are there, and drops those that nobody has
    /// used for long.
    func update() {
        // Released after the lock, because freeing an index takes time.
        var dropped: [Archive] = []
        let ended = turn.withLock { _ in
            let named = Set(
                surroundings.jobFileSystems().compactMap {
                    if case .archive(let container) = $0 { container } else { nil }
                }
            )
            var connected: [FileSystemID: Bool] = [:]
            for container in named {
                if case .connection = container.fileSystem {
                    connected[container.fileSystem] = isConnected(container.fileSystem)
                }
            }
            return state.withLock { state in
                let ended = forget(state.named.subtracting(named), in: &state)
                for container in named where connected[container.fileSystem] == true {
                    // Only this change: others come from the traffic of an opening itself.
                    if state.connected[container.fileSystem] == false {
                        state.containers[container]?.forgetFailure()
                    }
                    let needsOpening = state.containers[container]?.needsOpening ?? true
                    if needsOpening, !state.isShutDown { beginOpening(container, in: &state) }
                }
                state.named = named
                state.connected = connected
                dropped = dropUnused(in: &state)
                return ended
            }
        }
        for opening in ended { Self.end(opening) }
        withExtendedLifetime(dropped) {}
    }

    /// No active job names them any more, so that one that is tried again starts afresh. Returns the openings for which
    /// nobody waits now.
    private func forget(_ containers: Set<Location>, in state: inout State) -> [Opening] {
        containers.compactMap { container in
            state.containers[container]?.forgetFailure()
            defer { if state.containers[container]?.isEmpty == true { state.containers[container] = nil } }
            guard state.containers[container]?.opening?.waiting.isEmpty == true else { return nil }
            return state.containers[container]?.endOpening()
        }
    }

    private func dropUnused(in state: inout State) -> [Archive] {
        let unused = state.containers.filter { container, entry in
            entry.archive != nil && entry.opening == nil && !state.named.contains(container)
        }.sorted { $0.value.archive!.lastUse > $1.value.archive!.lastUse }
        return unused.dropFirst(Self.keptArchives).compactMap { container, entry in
            state.containers[container] = nil
            return entry.archive
        }
    }
}
