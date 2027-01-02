import Diagnostics
import EngineProtocol
import Foundation
import LocalFS
import Observation
import VFS

/// The files of servers that are open in an editor: gets them, uploads every save, and gives the local copies up
/// (transfers.md section 19). All windows share one.
@MainActor @Observable public final class RemoteEditRegistry {
    /// What the user has to hear or decide, one at a time.
    public enum Prompt: Equatable, Sendable {
        /// The local copies of these files have changes that were not uploaded.
        case unsent(names: [String])
        /// One of an earlier run of the app.
        case recovered(name: String)
        case cannotOpen(name: String, VFSError)
        /// The user wanted to upload these before something ended, and that has failed or has a question.
        case notUploaded(names: [String])
        /// The system has emptied the folder of the cache, or somebody else has.
        case copyRemoved(name: String)
    }

    public enum Choice: Sendable { case upload, discard, showLocalCopy, cancel }

    /// After the last event of a save: editors write in several steps.
    private static let settleTime = Duration.milliseconds(500)
    /// Of links that lead to links.
    private static let linkLimit = 8

    /// In the order in which they were opened.
    public private(set) var sessions: [RemoteEditSession] = []
    public var prompt: Prompt? { prompts.first?.prompt }

    private var prompts: [(prompt: Prompt, answer: @MainActor (Choice) -> Void)] = []
    @ObservationIgnored private let engine: JobEngine
    @ObservationIgnored private let transfers: TransferQueueModel
    @ObservationIgnored private let connections: ConnectionStates
    @ObservationIgnored private let system: RemoteEditSystem
    /// Does not follow a link.
    @ObservationIgnored private let stat: @Sendable (Location, _ followsLinks: Bool) async throws -> Entry
    /// `edit-sessions.json`. Nil for a test that keeps nothing.
    @ObservationIgnored private let store: URL?
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let log = Log(.appCore)
    /// A new session for the file waits for these, or it could lose its copy.
    @ObservationIgnored private var removals: [Location: Task<Void, Never>] = [:]
    @ObservationIgnored private var connected: Set<ConnectionID> = []
    /// What `restore` has yet to look at. Until then it is stored again with the sessions of this run.
    @ObservationIgnored private lazy var earlier = storedSessions()

    package init(
        engine: JobEngine, transfers: TransferQueueModel, connections: ConnectionStates, system: RemoteEditSystem,
        stat: @escaping @Sendable (Location, _ followsLinks: Bool) async throws -> Entry, store: URL?,
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping () -> Date = { Date() }
    ) {
        self.engine = engine
        self.transfers = transfers
        self.connections = connections
        self.system = system
        self.stat = stat
        self.store = store
        self.clock = clock
        self.now = now
        transfers.observe(self) { [weak self] in self?.queueChanged($0) }
        connected = connectedNow
        followConnections()
    }

    // MARK: - What the views ask

    /// Also of a file that a link in the folder leads to, by the place of the link.
    public func session(of location: Location) -> RemoteEditSession? {
        sessions.first { $0.location == location || $0.remote == location }
    }

    /// Those whose files show in the folder.
    public func sessions(in folder: Location) -> [RemoteEditSession] {
        sessions.filter { $0.location.fileSystem == folder.fileSystem && $0.location.path.parent == folder.path }
    }

    /// What a file view shows at the end of a row.
    package func mark(of location: Location) -> RemoteEditMark? {
        guard let session = session(of: location) else { return nil }
        return switch session.state {
        case .downloading, .uploading: .busy
        case .watching: .editing
        case .conflict, .failed: .problem
        }
    }

    /// The row of the upload that runs.
    public func upload(of session: RemoteEditSession) -> TransferJob? { session.job.flatMap(transfers.job) }

    // MARK: - Opening

    /// Edit in External Editor. A file that is open already comes to the front in its editor.
    public func edit(_ location: Location) {
        if let session = session(of: location) {
            guard let file = session.file, session.state != .downloading else { return }
            session.endsWhenUploaded = false
            session.waitsForUser = false
            Task {
                do {
                    // One of an earlier run whose editor had quit.
                    if session.watching == nil {
                        watch(session, try await system.watch(file.deletingLastPathComponent()))
                    }
                    let openIn = session.editor.flatMap { system.isRunning($0) ? $0 : nil }
                    session.editor = try await system.open(file, openIn)
                } catch { tellCannotOpen(session, error) }
                save()
            }
            return
        }
        let session = RemoteEditSession(location)
        sessions.append(session)
        session.opening = Task { await open(session) }
    }

    private func open(_ session: RemoteEditSession) async {
        do {
            session.remote = try await target(of: session.location)
            if let other = sessions.first(where: { $0 !== session && $0.remote == session.remote }) {
                // By a link. Both would have one copy.
                sessions.removeAll { $0 === session }
                return edit(other.location)
            }
            await removals[session.remote]?.value
            let file = try await engine.fetchForEditing(session.remote, discardingChanges: false)
            try Task.checkCancellation()
            try take(file, for: session)
            // Before the editor can save.
            let changes = try await system.watch(session.file!.deletingLastPathComponent())
            session.editor = try await system.open(session.file!, nil)
            try Task.checkCancellation()
            session.state = .watching
            watch(session, changes)
            earlier.removeAll { $0.remote == session.remote }
            save()
            // Changes of an earlier session that ended without its app.
            check(session)
        } catch {
            guard isOpen(session) else { return }
            close(session)
            let error = TransferQueueModel.vfsError(error)
            if error != .cancelled { tellCannotOpen(session, error) }
        }
    }

    private func tellCannotOpen(_ session: RemoteEditSession, _ error: any Error) {
        ask(.cannotOpen(name: session.name, TransferQueueModel.vfsError(error)))
    }

    private func take(_ file: CachedFile, for session: RemoteEditSession) throws {
        let url = URL(filePath: file.path, directoryHint: .notDirectory)
        guard let stamp = LocalStamp(url) else { throw VFSError.notFound(session.remote.path) }
        session.file = url
        session.baseline = file.snapshot
        session.uploaded = file.hasUnsentChanges ? nil : stamp
    }

    /// An upload would put a file in the place of a link, so the file is edited that it leads to.
    private func target(of location: Location) async throws -> Location {
        var target = location
        for _ in 0..<Self.linkLimit {
            let entry = try await stat(target, false)
            guard entry.kind == .symlink else {
                if entry.kind == .directory { throw VFSError.isADirectory(target.path) }
                guard target != location else { return location }
                // The text of a link can mean another place than it seems when a folder on the way is a link too.
                let original = try await stat(location, true)
                guard (entry.size, entry.modified) == (original.size, original.modified) else { break }
                return target
            }
            guard let text = entry.symlinkTarget, let path = target.path.resolvingLink(text) else { break }
            target = Location(fileSystem: location.fileSystem, path: path)
        }
        throw VFSError.unsupported(operation: "edit a link")
    }

    private func isOpen(_ session: RemoteEditSession) -> Bool { sessions.contains { $0 === session } }

    // MARK: - Watching

    private func watch(_ session: RemoteEditSession, _ changes: AsyncStream<DirectoryChange>) {
        session.watching = Task { [weak self, weak session, settleTime = Self.settleTime, clock, system] in
            var changes = changes
            while !Task.isCancelled {
                for await _ in changes {
                    guard let self, let session else { return }
                    settle(session)
                }
                // The folder was moved or removed, or its volume has gone. It can be back.
                try? await clock.sleep(for: settleTime)
                guard !Task.isCancelled, let self, let session, let file = session.file else { return }
                check(session)
                guard isOpen(session), let next = try? await system.watch(file.deletingLastPathComponent()) else {
                    return
                }
                changes = next
            }
        }
    }

    private func settle(_ session: RemoteEditSession) {
        session.settling?.cancel()
        session.settling = Task { [clock] in
            guard (try? await clock.sleep(for: Self.settleTime)) != nil else { return }
            check(session)
        }
    }

    /// Uploads the local copy if it has changed. While an upload runs, its end looks again.
    private func check(_ session: RemoteEditSession) {
        guard isOpen(session), !session.waitsForUser else { return }
        switch session.state {
        case .downloading, .conflict, .uploading: return
        case .watching, .failed: break
        }
        guard session.stamp != nil else {
            if session.isMissing { return copyIsGone(session) }
            session.isMissing = true
            return settle(session)
        }
        session.isMissing = false
        if session.hasUnsentChanges {
            if isConnected(session) { upload(session) } else { session.state = .failed(.connectionLost) }
        } else if session.state == .watching, session.endsWhenUploaded {
            close(session)
        }
    }

    private func copyIsGone(_ session: RemoteEditSession) {
        close(session)
        ask(.copyRemoved(name: session.name))
    }

    // MARK: - Uploading

    /// Upload Now and Retry Now.
    public func uploadNow(_ session: RemoteEditSession) {
        guard isOpen(session) else { return }
        session.waitsForUser = false
        session.settling?.cancel()
        if session.state == .uploading, let job = session.job, transfers.job(job)?.job.state == .paused {
            return goOn(session) { await $0.resume([job]) }
        }
        check(session)
    }

    /// With the job that the session has.
    private func goOn(_ session: RemoteEditSession, _ command: @escaping (TransferQueueModel) async -> Bool) {
        Task {
            if await !command(transfers), isOpen(session) { set(.failed(.connectionLost), of: session) }
        }
    }

    private func upload(_ session: RemoteEditSession) {
        guard let file = session.file, let stamp = session.stamp else { return }
        session.state = .uploading
        if let job = session.job, let row = transfers.job(job) {
            switch row.job.state {
            case .queued, .running, .waitingForConnection: return queueChanged(.jobs([job]))
            case .paused:
                return goOn(session) { await $0.resume([job]) }
            case .failed, .completedWithErrors:
                // The same row goes on, and reads the copy again.
                session.sending = stamp
                return goOn(session) { await $0.retryFailed(job) }
            case .completed: return finish(session, job)
            case .cancelled: break
            }
        }
        session.job = nil
        // Only when the engine has yet to read the copy, or a save in between would count as uploaded.
        session.sending = stamp
        let spec = JobSpec(
            operation: .uploadEditedFile(
                cachedFile: file.path(percentEncoded: false), destination: session.remote, baseline: session.baseline,
                ifRemoteChanged: .ask),
            origin: .remoteEdit)
        Task {
            do {
                let job = try await transfers.submit(spec)
                guard isOpen(session) else {
                    await transfers.cancel([job])
                    return
                }
                session.job = job
                session.hasRow = false
                save()
                // Its events can have come before the reply.
                queueChanged(.jobs([job]))
            } catch {
                session.state = .failed(TransferQueueModel.vfsError(error))
            }
        }
    }

    private func queueChanged(_ change: TransferChange) {
        let sessions: [RemoteEditSession] =
            switch change {
            case .jobs(let jobs): self.sessions.filter { $0.job.map(jobs.contains) ?? false }
            // A job can have left the queue with its journal.
            case .structure: self.sessions.filter { $0.job != nil }
            case .items, .problem: []
            }
        for session in sessions {
            guard let job = session.job, session.state != .downloading, !session.waitsForUser else { continue }
            jobChanged(job, of: session)
        }
    }

    private func jobChanged(_ job: JobID, of session: RemoteEditSession) {
        guard let row = transfers.job(job) else {
            guard session.hasRow else { return }
            session.job = nil
            return set(.failed(.cancelled), of: session)
        }
        session.hasRow = true
        switch row.job.state {
        case .queued, .running, .paused:
            // Any other question shows as a sheet, like those of every job.
            set(
                !row.needsDecision ? .uploading : row.question == .remoteChanged ? .conflict : .failed(.cancelled),
                of: session)
        case .waitingForConnection: set(.failed(.connectionLost), of: session)
        case .completed: finish(session, job)
        case .failed, .completedWithErrors:
            Task {
                let error = try? await transfers.topItem(of: job)?.lastError
                guard session.job == job, transfers.job(job)?.job.state.isTerminal == true else { return }
                set(.failed(error ?? .connectionLost), of: session)
            }
        case .cancelled:
            session.job = nil
            set(.failed(.cancelled), of: session)
        }
    }

    private func set(_ state: RemoteEditSession.State, of session: RemoteEditSession) {
        if session.state != state { session.state = state }
    }

    private func finish(_ session: RemoteEditSession, _ job: JobID) {
        Task {
            let item = try? await transfers.topItem(of: job)
            // Two events can have brought it here.
            guard isOpen(session), session.job == job else { return }
            // The job stays with the session, so Retry Now asks again.
            guard let item else { return set(.failed(.connectionLost), of: session) }
            session.job = nil
            if item.state == .skipped {
                // Discard Mine, from the panel. Skip for another question gives nothing up.
                let conflict = item.conflict
                guard conflict?.kind == .remoteChanged, conflict?.decision == .skip else {
                    return set(.failed(.cancelled), of: session)
                }
                return await discardMine(session)
            }
            if let snapshot = item.resultSnapshot { session.baseline = snapshot }
            session.uploaded = session.sending
            session.lastUpload = now()
            session.state = .watching
            save()
            // A save can be going on.
            if session.hasUnsentChanges { settle(session) } else { check(session) }
        }
    }

    // MARK: - A conflict

    public func overwrite(_ session: RemoteEditSession) {
        guard let conflict = question(of: session) else { return }
        session.sending = session.stamp
        session.discardError = nil
        session.state = .uploading
        Task { await transfers.resolve(conflict, with: .replace, applyToAll: false) }
    }

    /// The file of the server takes the place of the local copy. Until it is there, the question stays open.
    public func discardMine(_ session: RemoteEditSession) {
        guard session.state == .conflict else { return }
        Task { await discardMine(session) }
    }

    private func discardMine(_ session: RemoteEditSession) async {
        session.discardError = nil
        session.state = .downloading
        do {
            try take(try await engine.fetchForEditing(session.remote, discardingChanges: true), for: session)
        } catch {
            let error = TransferQueueModel.vfsError(error)
            guard isOpen(session) else { return }
            if case .notFound = error, question(of: session)?.destination == nil {
                // Nor has the server one, and the user does not want this one.
                session.discard()
                return close(session)
            }
            if session.job == nil {
                session.state = .failed(error)
            } else {
                session.discardError = error
                session.state = .conflict
                queueChanged(.structure)
            }
            return
        }
        guard isOpen(session) else { return }
        let conflict = question(of: session)
        session.job = nil
        session.state = .watching
        save()
        if let conflict { await transfers.resolve(conflict, with: .skip, applyToAll: false) }
        check(session)
    }

    /// What the user has to decide about the file on the server.
    public func question(of session: RemoteEditSession) -> Conflict? {
        session.job.flatMap { transfers.openQuestion(of: $0, preferring: nil)?.conflict }
            .flatMap { $0.kind == .remoteChanged ? $0 : nil }
    }

    // MARK: - The connection

    /// One that was closed because nobody used it is opened by the next job.
    private func isConnected(_ session: RemoteEditSession) -> Bool {
        connections.isConnected(session.remote.fileSystem)
            || session.remote.fileSystem.connectionID.map { connections.states[$0] == .disconnected(.idle) } ?? false
    }

    private func followConnections() {
        track(for: self) {
            _ = connections.states
        } onChange: { registry in
            Task { [weak registry] in
                registry?.followConnections()
                registry?.connectionsChanged()
            }
        }
    }

    private var connectedNow: Set<ConnectionID> {
        Set(connections.states.filter { $0.value == .connected }.keys)
    }

    /// What has failed is tried again when its connection is back.
    private func connectionsChanged() {
        let new = connectedNow.subtracting(connected)
        connected = connectedNow
        for session in sessions {
            guard let connection = session.remote.fileSystem.connectionID, new.contains(connection),
                case .failed = session.state
            else { continue }
            settle(session)
        }
    }

    // MARK: - Ending

    /// An app has quit. What is not uploaded yet still is, and nobody is asked.
    public func editorQuit(_ bundleID: String) {
        for session in sessions where session.editor?.bundleID == bundleID && session.state != .downloading {
            session.endsWhenUploaded = true
            check(session)
        }
    }

    /// Stop Editing.
    public func stop(_ session: RemoteEditSession) {
        Task { if await settleUnsent([session]) { close(session) } }
    }

    /// Before the user disconnects. False if the connection is to stay.
    package func endAll(on connection: ConnectionID) async -> Bool {
        let ending = { self.sessions.filter { $0.remote.fileSystem.connectionID == connection } }
        guard await settleUnsent(ending().filter { !$0.waitsForUser }) else { return false }
        for session in ending() where !session.waitsForUser { close(session) }
        return true
    }

    /// Whether the app has to ask before it quits.
    public var asksBeforeQuit: Bool { sessions.contains { !$0.waitsForUser && $0.hasUnsentChanges } }

    /// Before the app quits. False if it is to go on. The sessions go on until `end`.
    public func prepareToQuit() async -> Bool { await settleUnsent(sessions.filter { !$0.waitsForUser }) }

    /// The app does not quit after all.
    public func quitWasCancelled() { for session in sessions { session.discarded = nil } }

    /// For the end of the app. Returns when the engine has removed the copies. One with changes stays, and the next launch
    /// asks about it.
    public func end() async {
        for session in sessions where !session.hasUnsentChanges { close(session) }
        for removal in removals.values { await removal.value }
    }

    /// For an end of the app without an engine, which a request would launch: what the user has discarded goes at once.
    func removeDiscarded() {
        for session in sessions {
            guard let file = session.file, let stamp = session.stamp, stamp == session.discarded else { continue }
            session.stop()
            try? FileManager.default.removeItem(at: file)
            sessions.removeAll { $0 === session }
        }
        save()
    }

    /// Asks about changes that are not uploaded, and waits for the uploads that the user wants. False if the sessions are
    /// to go on: the user has said so, or an upload has failed or has a question, which the banner then shows.
    private func settleUnsent(_ ending: [RemoteEditSession]) async -> Bool {
        let unsent = ending.filter(\.hasUnsentChanges)
        guard !unsent.isEmpty else { return true }
        let choice = await withCheckedContinuation { continuation in
            ask(.unsent(names: unsent.map(\.name))) { continuation.resume(returning: $0) }
        }
        switch choice {
        case .upload:
            var next = unsent
            while !next.isEmpty {
                for session in next { uploadNow(session) }
                for await isUnderWay in Observations({ unsent.contains { $0.state == .uploading } }) where !isUnderWay {
                    break
                }
                // Saved again meanwhile.
                next = unsent.filter { isOpen($0) && $0.state == .watching && $0.hasUnsentChanges }
            }
            let failed = unsent.filter { isOpen($0) && ($0.state != .watching || $0.hasUnsentChanges) }
            if !failed.isEmpty { ask(.notUploaded(names: failed.map(\.name))) }
            return failed.isEmpty
        case .discard:
            for session in unsent {
                session.discard()
                // Or the queue would hold up the quit.
                if let job = session.job { await transfers.cancel([job]) }
            }
            return true
        case .showLocalCopy, .cancel: return false
        }
    }

    /// The engine removes the copy. One with changes stays, unless the user has discarded them.
    private func close(_ session: RemoteEditSession) {
        guard isOpen(session) else { return }
        session.stop()
        sessions.removeAll { $0 === session }
        save()
        let job = session.job
        let location = session.remote
        let before = removals[location]
        removals[location] = Task {
            [engine, transfers, discards = session.discarded != nil && session.stamp == session.discarded] in
            await before?.value
            if let job, transfers.job(job)?.job.state.isTerminal == false { await transfers.cancel([job]) }
            _ = try? await engine.send(.removeFromCache(location, purpose: .edit, discardingChanges: discards))
        }
    }

    // MARK: - Questions

    private func ask(_ prompt: Prompt, answer: @escaping @MainActor (Choice) -> Void = { _ in }) {
        prompts.append((prompt, answer))
    }

    /// Answers `prompt`.
    public func answer(_ choice: Choice) {
        guard !prompts.isEmpty else { return }
        prompts.removeFirst().answer(choice)
    }

    // MARK: - The sessions of an earlier run

    /// Call it once, when the queue has been read.
    package func restore() async {
        guard !earlier.isEmpty else { return }
        while !earlier.isEmpty {
            let session = earlier.removeFirst().session
            guard self.session(of: session.location) == nil, session.stamp != nil, let file = session.file,
                let editor = session.editor
            else { continue }
            sessions.append(session)
            let isUnsent = session.hasUnsentChanges
            session.waitsForUser = isUnsent
            session.state = isUnsent ? .failed(.cancelled) : .watching
            let isEdited = system.isRunning(editor)
            session.endsWhenUploaded = !isEdited
            if isEdited, let changes = try? await system.watch(file.deletingLastPathComponent()) {
                watch(session, changes)
            }
            if isUnsent {
                ask(.recovered(name: session.name)) { [weak self] in self?.recover(session, $0) }
            } else {
                check(session)
            }
        }
        save()
    }

    private func storedSessions() -> [StoredEditSession] {
        guard let store, let data = try? Data(contentsOf: store) else { return [] }
        do { return try JSONDecoder().decode([StoredEditSession].self, from: data) } catch {
            log.error("Cannot read the edit sessions of the last run")
            return []
        }
    }

    private func recover(_ session: RemoteEditSession, _ choice: Choice) {
        switch choice {
        case .upload: uploadNow(session)
        case .discard:
            session.discard()
            close(session)
        case .showLocalCopy: showLocalCopy(session)
        case .cancel: break
        }
    }

    public func showLocalCopy(_ session: RemoteEditSession) { session.file.map(system.reveal) }

    /// After every change that the next launch needs to know of.
    private func save() {
        guard let store else { return }
        let stored = earlier + sessions.compactMap(StoredEditSession.init)
        do {
            if stored.isEmpty {
                try? FileManager.default.removeItem(at: store)
            } else {
                try FileManager.default.createDirectory(
                    at: store.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(stored).write(to: store, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: store.path(percentEncoded: false))
            }
        } catch {
            log.error("Cannot store the edit sessions: \(.public(String(reflecting: type(of: error))))")
        }
    }
}

extension VFSPath {
    /// Where a link at this path leads to, from its text alone.
    fileprivate func resolvingLink(_ text: String) -> VFSPath? {
        // What is no valid text arrives with replacement characters.
        guard !text.isEmpty, !text.unicodeScalars.contains("\u{FFFD}") else { return nil }
        var names = text.hasPrefix("/") ? [] : Array(components.dropLast())
        for part in text.utf8.split(separator: 0x2F) {
            switch String(decoding: part, as: UTF8.self) {
            case ".": break
            case "..": _ = names.popLast()
            default: names.append(FileName(raw: Data(part)))
            }
        }
        return try? VFSPath(components: names)
    }
}
