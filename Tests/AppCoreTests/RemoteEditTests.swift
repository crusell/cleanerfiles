import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A server with one file, a cache folder and a queue, without an engine.
@MainActor private final class EditEngine {
    let root = FileManager.default.temporaryDirectory.appending(path: "RemoteEdit-\(UUID())")
    var requests: [Request] = []
    var fetches: [(file: Location, discards: Bool)] = []
    /// What the next fetches do instead of giving the file.
    var fetchError: VFSError?
    var submitError: VFSError?
    /// The next fetch waits until this is called.
    var holdsFetch = false
    var release: CheckedContinuation<Void, Never>?
    var content = "server"
    var unsent = false
    var jobs: [Job] = []
    var items: [JobID: JobItem] = [:]
    var receive: (EngineEvent) -> Void = { _ in }
    private var revision: UInt64 = 0

    var file: URL { root.appending(path: "cache/notes.txt") }

    var engine: JobEngine {
        JobEngine(
            send: { try await self.send($0) }, status: { JobEngineDouble.running }, renewSession: {},
            allowRelaunch: {})
    }

    private func fetch(_ file: Location, _ discards: Bool) async throws -> CachedFile {
        fetches.append((file, discards))
        if holdsFetch { await withCheckedContinuation { release = $0 } }
        if let fetchError { throw fetchError }
        if !unsent { try write(content) }
        return CachedFile(
            path: self.file.path(percentEncoded: false), snapshot: snapshot(1), hasUnsentChanges: unsent)
    }

    private func send(_ request: Request) async throws -> Reply {
        requests.append(request)
        switch request {
        case .fetchToCache(let file, .edit, let discards): return .cachedFile(try await fetch(file, discards))
        case .submit(let spec):
            if let submitError { throw submitError }
            var job = transferJob(UUID(), .queued, spec.operation)
            job.spec = spec
            jobs.append(job)
            return .jobID(job.id)
        case .listJobs: return .jobs(jobs)
        case .jobItems(let job, _):
            return .jobItems(JobItemPage(items: [items[job]].compactMap(\.self), hasMore: false))
        case .cancel(let job): change(job, .cancelled)
        case .retryFailed(let job): change(job, .queued)
        default: break
        }
        return .done
    }

    /// As an editor does: a new file in the place of the old one.
    func write(_ text: String) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file, options: .atomic)
    }

    func snapshot(_ number: Int64) -> Snapshot {
        Snapshot(
            size: 1, modified: Timestamp(seconds: number, nanoseconds: 0, precision: .second, zoneKnown: true),
            etag: nil)
    }

    func change(_ job: JobID, _ state: JobState, decisions: Int = 0) {
        revision += 1
        if let index = jobs.firstIndex(where: { $0.id == job }) {
            jobs[index].state = state
            jobs[index].revision = revision
            jobs[index].counters = transferCounters(decisions: decisions)
        }
        receive(transferChange(job, state, decisions: decisions, revision: revision))
    }

    func end(
        _ job: JobID, _ state: JobState, item: JobItem.State, error: VFSError? = nil, result: Int64? = nil,
        skipped: ConflictKind? = nil
    ) {
        items[job] = JobItem(
            id: 1, jobID: job, kind: .file, action: .copy, source: nil, destination: nil, size: 1, bytesDone: 0,
            state: item, lastError: error,
            conflict: skipped.map { .init(kind: $0, decision: .skip) }, resultPath: nil,
            resultSnapshot: result.map(snapshot),
            wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil)
        change(job, state)
    }

    var uploads: [(destination: Location, baseline: Snapshot)] {
        requests.compactMap {
            guard case .submit(let spec) = $0,
                case .uploadEditedFile(let path, let destination, let baseline, .ask) = spec.operation,
                spec.origin == .remoteEdit, path == file.path(percentEncoded: false)
            else { return nil }
            return (destination, baseline)
        }
    }

    /// Whether changes were discarded, of each removal.
    var removals: [Bool] {
        requests.compactMap { if case .removeFromCache(_, .edit, let discards) = $0 { discards } else { nil } }
    }

    var cancels: [JobID] { requests.compactMap { if case .cancel(let job) = $0 { job } else { nil } } }

    var resolutions: [ConflictDecision] {
        requests.compactMap { if case .resolveConflict(let resolution) = $0 { resolution.decision } else { nil } }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_RemoteEdit {
    private let server = EditEngine()
    private let clock = ManualClock()
    private let connection = ConnectionID()
    private let connections = ConnectionStates()
    private let transfers: TransferQueueModel
    private var editor = EditorApp(bundleID: "test.editor", name: "Editor")
    private let opened = Recorder<URL>()
    private let revealed = Recorder<URL>()
    private var isEditorRunning = true
    private var openError: VFSError?
    /// Of the folder that is watched.
    private var changes: AsyncStream<DirectoryChange>.Continuation?
    private var entries: [Location: Entry] = [:]
    private lazy var registry = makeRegistry()
    private var store: URL { server.root.appending(path: "edit-sessions.json") }
    private var notes: Location { try! location("folder", "notes.txt", in: .connection(connection)) }

    init() throws {
        transfers = TransferQueueModel(engine: server.engine)
        try FileManager.default.createDirectory(at: server.root, withIntermediateDirectories: true)
        server.receive = { [transfers] in _ = transfers.receive($0) }
        connections.add(connection)
        _ = connections.change(connection, to: .connected)
    }

    deinit { try? FileManager.default.removeItem(at: server.root) }

    private func makeRegistry() -> RemoteEditRegistry {
        RemoteEditRegistry(
            engine: server.engine, transfers: transfers, connections: connections,
            system: RemoteEditSystem(
                open: { [unowned self] file, openIn in
                    if let openError { throw openError }
                    opened.append(file)
                    return openIn ?? editor
                }, isRunning: { [unowned self] _ in isEditorRunning }, reveal: { [revealed] in revealed.append($0) },
                watch: { _ in await self.watch() }),
            stat: { file, _ in await self.entry(file) }, store: store, clock: clock,
            now: { Date(timeIntervalSince1970: 7) })
    }

    private func watch() -> AsyncStream<DirectoryChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: DirectoryChange.self)
        changes = continuation
        return stream
    }

    private func entry(_ file: Location) -> Entry {
        entries[file]
            ?? Entry(name: file.path.components.last!, kind: .file, size: 1, isHidden: false, backendSpecific: [:])
    }

    /// Opens the file and waits until it is watched.
    private func open() async throws -> RemoteEditSession {
        registry.edit(notes)
        let session = try #require(registry.session(of: notes))
        #expect(session.state == .downloading)
        try await until { session.state != .downloading }
        return session
    }

    private func save(_ text: String) throws {
        try server.write(text)
        changes?.yield(.changed)
    }

    /// Lets the 500 ms after a save pass.
    private func settle() async throws {
        try await until { clock.sleeps.contains(.milliseconds(500)) }
        clock.advance(by: .milliseconds(500))
    }

    /// Saves and waits for the job of the upload.
    private func upload(_ session: RemoteEditSession, _ text: String = "mine") async throws -> JobID {
        let count = server.uploads.count
        try save(text)
        try await settle()
        try await until { server.uploads.count == count + 1 && session.job != nil }
        try await until { transfers.job(session.job!) != nil }
        return session.job!
    }

    /// An upload that asks.
    private func conflict(_ session: RemoteEditSession) async throws -> JobID {
        let job = try await upload(session)
        server.change(job, .running, decisions: 1)
        _ = transfers.receive(
            .conflictRaised(
                Conflict(
                    jobID: job, itemID: 1, kind: .remoteChanged, source: nil, destination: nil, remaining: 0)))
        try await until { session.state == .conflict }
        return job
    }

    private func quiet() async throws {
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(5))
            await mainActorTurns()
        }
    }

    // MARK: - Opening

    @Test("F4 downloads the file, opens it and watches it")
    func opening() async throws {
        let session = try await open()
        #expect(session.state == .watching && session.editor == editor)
        #expect(opened.values == [server.file])
        #expect(server.fetches.map(\.file) == [notes] && server.fetches.map(\.discards) == [false])
        #expect(registry.sessions(in: Location(fileSystem: notes.fileSystem, path: notes.path.parent!)).count == 1)
        #expect(server.uploads.isEmpty)
    }

    @Test("A file that is open comes to the front instead of a second session")
    func openedTwice() async throws {
        _ = try await open()
        registry.edit(notes)
        try await until { opened.values.count == 2 }
        #expect(registry.sessions.count == 1 && server.fetches.count == 1)
    }

    @Test("A file stays in the app that has it open when another editor is chosen, until that app has quit")
    func anotherEditor() async throws {
        let (session, first) = (try await open(), editor)
        editor = EditorApp(bundleID: "test.other", name: "Other")
        registry.edit(notes)
        try await until { opened.values.count == 2 }
        #expect(session.editor == first)
        isEditorRunning = false
        registry.edit(notes)
        try await until { opened.values.count == 3 && session.editor == editor }
    }

    @Test("A failed download tells why and leaves nothing behind")
    func failedDownload() async throws {
        server.fetchError = .permissionDenied(notes.path)
        registry.edit(notes)
        try await until { registry.prompt != nil }
        #expect(registry.prompt == .cannotOpen(name: "notes.txt", .permissionDenied(notes.path)))
        #expect(registry.sessions.isEmpty && opened.values.isEmpty)
        registry.answer(.cancel)
        #expect(registry.prompt == nil)
    }

    @Test("Without an editor the copy is removed")
    func noEditor() async throws {
        openError = .unsupported(operation: "open")
        registry.edit(notes)
        try await until { registry.prompt != nil && server.removals == [false] }
        #expect(registry.sessions.isEmpty)
    }

    @Test("Of a link the file is edited that it leads to")
    func link() async throws {
        let target = try location("other", "real.txt", in: notes.fileSystem)
        entries[notes] = Entry(
            name: name("notes.txt"), kind: .symlink, size: 1, symlinkTarget: "../other/real.txt", isHidden: false,
            backendSpecific: [:])
        // What `stat` gives when it follows the link is the same file.
        let session = try await open()
        #expect(server.fetches.map(\.file) == [target])
        #expect(registry.session(of: notes) === session && registry.session(of: target) === session)
    }

    // MARK: - Uploading

    @Test("One upload for one save, with every state, and the next one starts from its result")
    func uploading() async throws {
        let session = try await open()
        let job = try await upload(session)
        #expect(session.state == .uploading)
        server.change(job, .running)
        #expect(session.state == .uploading)
        server.end(job, .completed, item: .done, result: 2)
        try await until { session.state == .watching }
        #expect(session.lastUpload == Date(timeIntervalSince1970: 7) && session.job == nil)
        #expect(server.uploads.map(\.baseline) == [server.snapshot(1)])

        _ = try await upload(session, "mine again")
        #expect(server.uploads.map(\.baseline) == [server.snapshot(1), server.snapshot(2)])
        #expect(server.uploads.allSatisfy { $0.destination == notes })
    }

    @Test("Rapid saves are one upload, 500 ms after the last one")
    func rapidSaves() async throws {
        let session = try await open()
        for number in 1...4 {
            try save("save \(number)")
            // The save before it has ended its wait by then.
            try await quiet()
            #expect(clock.sleeps == [.milliseconds(500)])
            clock.advance(by: .milliseconds(499))
        }
        try await quiet()
        #expect(server.uploads.isEmpty)
        clock.advance(by: .milliseconds(1))
        try await until { session.job != nil }
        try await quiet()
        #expect(server.uploads.count == 1)
    }

    @Test("An event without a change uploads nothing")
    func noChange() async throws {
        let session = try await open()
        changes?.yield(.changed)
        try await settle()
        try await quiet()
        #expect(server.uploads.isEmpty && session.state == .watching)
    }

    @Test("Saves during an upload are one more upload after it")
    func saveDuringUpload() async throws {
        let session = try await open()
        let job = try await upload(session)
        server.change(job, .running)
        for text in ["second", "the third"] {
            try save(text)
            try await settle()
        }
        try await quiet()
        #expect(server.uploads.count == 1, "At most one at a time")
        server.end(job, .completed, item: .done, result: 2)
        try await until { session.state == .watching }
        try await quiet()
        #expect(server.uploads.count == 1, "The last save can be going on")
        try await settle()
        try await until { server.uploads.count == 2 }
        try await until { session.job.map { self.transfers.job($0) != nil } ?? false }
        server.end(session.job!, .completed, item: .done, result: 3)
        try await until { session.state == .watching }
        try await quiet()
        #expect(server.uploads.count == 2)
    }

    @Test("A failed upload says why, and Retry Now goes on with the same job")
    func failedUpload() async throws {
        let session = try await open()
        let job = try await upload(session)
        server.end(job, .failed, item: .failed, error: .permissionDenied(notes.path))
        try await until { session.state == .failed(.permissionDenied(notes.path)) }
        registry.uploadNow(session)
        try await until { server.requests.contains(.retryFailed(job)) }
        server.end(job, .completed, item: .done, result: 2)
        try await until { session.state == .watching }
        #expect(server.uploads.count == 1)
    }

    @Test("A save without a connection is uploaded when it is back")
    func reconnect() async throws {
        let session = try await open()
        _ = connections.change(connection, to: .disconnected(.failed(.connectionLost)))
        try save("mine")
        try await settle()
        try await until { session.state == .failed(.connectionLost) }
        #expect(server.uploads.isEmpty)
        try await quiet()
        _ = connections.change(connection, to: .connected)
        try await settle()
        try await until { server.uploads.count == 1 }
    }

    @Test("A copy that has gone ends the session with an error that says so")
    func copyRemoved() async throws {
        _ = try await open()
        try FileManager.default.removeItem(at: server.file)
        changes?.yield(.changed)
        try await settle()
        try await quiet()
        #expect(registry.prompt == nil, "An editor can have moved it aside to write a new one")
        try await settle()
        try await until { registry.prompt != nil }
        #expect(registry.prompt == .copyRemoved(name: "notes.txt") && registry.sessions.isEmpty)
        #expect(server.uploads.isEmpty)
    }

    @Test("The same when the whole folder goes, which ends the watching")
    func folderRemoved() async throws {
        _ = try await open()
        try FileManager.default.removeItem(at: server.file.deletingLastPathComponent())
        changes?.finish()
        try await settle()
        try await quiet()
        try await settle()
        try await until { registry.prompt == .copyRemoved(name: "notes.txt") }
    }

    @Test("A connection that is closed because nobody used it takes the upload, which opens it again")
    func idleConnection() async throws {
        let session = try await open()
        _ = connections.change(connection, to: .disconnected(.idle))
        _ = try await upload(session)
        #expect(session.state == .uploading)
    }

    @Test("An upload that was paused goes on with Upload Now")
    func pausedUpload() async throws {
        let session = try await open()
        let job = try await upload(session)
        server.change(job, .paused)
        registry.uploadNow(session)
        try await until { server.requests.contains(.resume(job)) }
    }

    @Test("When its job leaves the queue, the changes are to be uploaded again")
    func lostJob() async throws {
        let session = try await open()
        let job = try await upload(session)
        server.change(job, .running)
        server.jobs = []
        await transfers.load()
        try await until { session.state == .failed(.cancelled) }
        #expect(session.job == nil)
        registry.uploadNow(session)
        try await until { server.uploads.count == 2 }
    }

    @Test("Two places of one file share the session")
    func linkToAnOpenFile() async throws {
        let session = try await open()
        let link = try location("folder", "link.txt", in: notes.fileSystem)
        entries[link] = Entry(
            name: name("link.txt"), kind: .symlink, size: 1, symlinkTarget: "notes.txt", isHidden: false,
            backendSpecific: [:])
        registry.edit(link)
        try await until { opened.values.count == 2 }
        #expect(registry.sessions.count == 1 && registry.sessions.first === session)
        #expect(server.fetches.count == 1 && server.removals.isEmpty)
    }

    // MARK: - Conflicts

    @Test("Another question of the upload is no conflict, and Skip for it discards nothing")
    func otherQuestion() async throws {
        let session = try await open()
        let job = try await upload(session)
        server.change(job, .running, decisions: 1)
        _ = transfers.receive(
            .conflictRaised(
                Conflict(
                    jobID: job, itemID: 1, kind: .partialExists, source: nil, destination: nil, remaining: 0)))
        try await until { session.state == .failed(.cancelled) }
        server.end(job, .completed, item: .skipped, skipped: .partialExists)
        try await until { session.job == nil }
        #expect(session.state == .failed(.cancelled) && server.fetches.count == 1)
        #expect(try String(contentsOf: server.file, encoding: .utf8) == "mine")
        registry.uploadNow(session)
        try await until { server.uploads.count == 2 }
    }

    @Test("Discard Mine ends the session when the server has the file no more")
    func discardOfADeletedFile() async throws {
        let session = try await open()
        _ = try await conflict(session)
        server.fetchError = .notFound(notes.path)
        registry.discardMine(session)
        try await until { registry.sessions.isEmpty && server.removals == [true] }
        #expect(registry.prompt == nil)
    }

    @Test("Overwrite uploads the changes")
    func overwrite() async throws {
        let session = try await open()
        let job = try await conflict(session)
        registry.overwrite(session)
        try await until { server.resolutions == [.replace] }
        server.end(job, .completed, item: .done, result: 2)
        try await until { session.state == .watching }
    }

    @Test("A save while the question is open uploads nothing")
    func saveDuringConflict() async throws {
        let session = try await open()
        _ = try await conflict(session)
        try save("more of mine")
        try await settle()
        try await quiet()
        #expect(server.uploads.count == 1 && session.state == .conflict)
    }

    @Test("Discard Mine gets the file of the server, and then answers the question")
    func discardMine() async throws {
        let session = try await open()
        _ = try await conflict(session)
        server.content = "theirs"
        registry.discardMine(session)
        try await until { server.resolutions == [.skip] }
        #expect(server.fetches.map(\.discards) == [false, true] && session.state == .watching)
        #expect(try String(contentsOf: server.file, encoding: .utf8) == "theirs")
        try await quiet()
        #expect(server.uploads.count == 1)
    }

    @Test("When that download fails, the changes and the question stay")
    func failedDiscard() async throws {
        let session = try await open()
        _ = try await conflict(session)
        server.fetchError = .connectionLost
        registry.discardMine(session)
        try await until { session.discardError == .connectionLost }
        #expect(session.state == .conflict && server.resolutions.isEmpty)
        #expect(try String(contentsOf: server.file, encoding: .utf8) == "mine")
    }

    @Test("Discard Mine in the sheet of the Transfers panel does the same")
    func discardInSheet() async throws {
        let session = try await open()
        let job = try await conflict(session)
        server.content = "theirs"
        server.end(job, .completed, item: .skipped, skipped: .remoteChanged)
        try await until { server.fetches.map(\.discards) == [false, true] && session.state == .watching }
        #expect(session.lastUpload == nil)
    }

    // MARK: - Ending

    @Test("Stop Editing without changes removes the copy at once")
    func stop() async throws {
        let session = try await open()
        registry.stop(session)
        try await until { server.removals == [false] }
        #expect(registry.sessions.isEmpty && registry.prompt == nil)
        #expect(!FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
    }

    @Test("Stop Editing with changes asks", arguments: [RemoteEditRegistry.Choice.upload, .discard, .cancel])
    func stopWithChanges(_ choice: RemoteEditRegistry.Choice) async throws {
        let session = try await open()
        try server.write("mine")
        registry.stop(session)
        try await until { registry.prompt == .unsent(names: ["notes.txt"]) }
        registry.answer(choice)
        switch choice {
        case .upload:
            try await until { session.job.map { self.transfers.job($0) != nil } ?? false }
            #expect(registry.sessions.count == 1, "It waits for the upload")
            server.end(session.job!, .completed, item: .done, result: 2)
            try await until { server.removals == [false] }
        case .discard:
            try await until { server.removals == [true] }
            #expect(server.uploads.isEmpty)
        default:
            try await quiet()
            #expect(registry.sessions.count == 1 && server.removals.isEmpty)
        }
    }

    @Test("When the editor quits, what is not uploaded is, and then the session ends")
    func editorQuits() async throws {
        let session = try await open()
        registry.editorQuit("another.app")
        #expect(registry.sessions.count == 1)
        try server.write("mine")
        registry.editorQuit(editor.bundleID)
        try await until { session.job.map { self.transfers.job($0) != nil } ?? false }
        server.end(session.job!, .completed, item: .done, result: 2)
        try await until { registry.sessions.isEmpty && server.removals == [false] }
        #expect(registry.prompt == nil)
    }

    @Test("Before disconnecting, changes are asked about, and Cancel stays connected")
    func disconnect() async throws {
        _ = try await open()
        #expect(await registry.endAll(on: ConnectionID()) && registry.sessions.count == 1)
        try server.write("mine")
        let first = Task { await registry.endAll(on: connection) }
        try await until { registry.prompt == .unsent(names: ["notes.txt"]) }
        registry.answer(.cancel)
        #expect(await !first.value && registry.sessions.count == 1)
        let second = Task { await registry.endAll(on: connection) }
        try await until { registry.prompt != nil }
        registry.answer(.discard)
        #expect(await second.value && registry.sessions.isEmpty)
    }

    @Test("A copy with changes is not removed at quit, one without is")
    func quit() async throws {
        _ = try await open()
        try server.write("mine")
        await registry.end()
        #expect(registry.sessions.count == 1 && server.removals.isEmpty)
        #expect(FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
        try server.write("server")
        let quitting = Task { await registry.prepareToQuit() }
        try await until { registry.prompt == .unsent(names: ["notes.txt"]) }
        registry.answer(.discard)
        #expect(await quitting.value && registry.sessions.count == 1, "Until the app really quits")
        await registry.end()
        #expect(registry.sessions.isEmpty && server.removals == [true])
    }

    @Test("An upload that fails before a quit keeps the app open")
    func failedUploadAtQuit() async throws {
        let session = try await open()
        try server.write("mine")
        let quitting = Task { await registry.prepareToQuit() }
        try await until { registry.prompt != nil }
        registry.answer(.upload)
        try await until { session.job.map { self.transfers.job($0) != nil } ?? false }
        server.end(session.job!, .failed, item: .failed, error: .connectionLost)
        #expect(await !quitting.value && registry.sessions.count == 1)
        #expect(registry.prompt == .notUploaded(names: ["notes.txt"]))
    }

    @Test("Quitting asks about the edits first", arguments: [RemoteEditRegistry.Choice.cancel, .discard])
    func quitGate(_ choice: RemoteEditRegistry.Choice) async throws {
        _ = try await open()
        let replies = Recorder<Bool>()
        let gate = QuitGate(transfers: transfers, engine: server.engine, edits: registry, clock: clock)
        gate.onReply = { replies.append($0) }
        gate.beforeShutdown = { [registry] in await registry.end() }
        try server.write("mine")
        #expect(gate.shouldTerminate() == .later && gate.shouldTerminate() == .later)
        try await until { registry.prompt == .unsent(names: ["notes.txt"]) }
        #expect(gate.question == nil && replies.values.isEmpty)
        registry.answer(choice)
        try await until { !replies.values.isEmpty }
        #expect(replies.values == [choice == .discard] && registry.prompt == nil)
        #expect(server.removals == (choice == .discard ? [true] : []))
        #expect(server.requests.contains(.prepareShutdown) == (choice == .discard))
        #expect(registry.asksBeforeQuit == (choice == .cancel), "Cancel takes nothing back from the user")
    }

    @Test("Discard at a quit without an engine is not forgotten")
    func discardWithoutEngine() async throws {
        _ = try await open()
        var engine = server.engine
        engine.status = { .stopped }
        let gate = QuitGate(transfers: transfers, engine: engine, edits: registry, clock: clock)
        let replies = Recorder<Bool>()
        gate.onReply = { replies.append($0) }
        try server.write("mine")
        _ = gate.shouldTerminate()
        try await until { registry.prompt != nil }
        registry.answer(.discard)
        try await until { replies.values == [true] }
        #expect(!FileManager.default.fileExists(atPath: server.file.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: store.path(percentEncoded: false)))
        #expect(server.removals.isEmpty, "It would launch the engine")
    }

    @Test("A save after Discard is not discarded with the rest")
    func saveAfterDiscard() async throws {
        let session = try await open()
        try server.write("mine")
        let quitting = Task { await registry.prepareToQuit() }
        try await until { registry.prompt != nil }
        registry.answer(.discard)
        #expect(await quitting.value && !registry.asksBeforeQuit)
        try server.write("more of mine")
        #expect(registry.asksBeforeQuit)
        await registry.end()
        #expect(registry.sessions.first === session && server.removals.isEmpty)
    }

    // MARK: - After a crash

    @Test(
        "The next launch asks about changes that were not uploaded",
        arguments: [RemoteEditRegistry.Choice.upload, .discard, .showLocalCopy])
    func recovery(_ choice: RemoteEditRegistry.Choice) async throws {
        _ = try await open()
        try server.write("mine")
        // The first app is gone without having ended anything.
        let next = makeRegistry()
        await next.restore()
        #expect(next.prompt == .recovered(name: "notes.txt"))
        try await quiet()
        #expect(server.uploads.isEmpty && server.removals.isEmpty, "Nothing before the answer")
        next.answer(choice)
        switch choice {
        case .upload:
            try await until { server.uploads.count == 1 }
            #expect(server.uploads.map(\.baseline) == [server.snapshot(1)])
        case .discard: try await until { server.removals == [true] }
        default:
            #expect(revealed.values == [server.file] && next.sessions.count == 1)
        }
    }

    @Test("A recovered file that was only looked at still asks at the end, and can be edited again")
    func recoveredSession() async throws {
        _ = try await open()
        try server.write("mine")
        isEditorRunning = false
        let next = makeRegistry()
        await next.restore()
        next.answer(.showLocalCopy)
        let session = try #require(next.sessions.first)
        next.stop(session)
        try await until { next.prompt == .unsent(names: ["notes.txt"]) }
        next.answer(.cancel)

        next.edit(notes)
        try await until { opened.values.count == 2 }
        try await quiet()
        try save("more of mine")
        try await settle()
        try await until { server.uploads.count == 1 }
        #expect(next.sessions.count == 1)
    }

    @Test("Without changes the session goes on while its editor runs, and ends otherwise", arguments: [true, false])
    func recoveryWithoutChanges(isRunning: Bool) async throws {
        _ = try await open()
        isEditorRunning = isRunning
        let next = makeRegistry()
        await next.restore()
        #expect(next.prompt == nil && next.sessions.count == (isRunning ? 1 : 0))
        if isRunning {
            try save("mine")
            try await settle()
            try await until { server.uploads.count == 1 }
        } else {
            try await until { server.removals == [false] }
        }
    }

    @Test("What happens before the sessions are restored does not forget them", arguments: [true, false])
    func earlyEnd(opensFile: Bool) async throws {
        _ = try await open()
        try server.write("mine")
        let next = makeRegistry()
        if opensFile {
            next.edit(notes)
            try await until { next.sessions.first?.state != .downloading }
            #expect(storedCount == 1, "The new session has taken the place of the old one")
        } else {
            next.removeDiscarded()
            #expect(storedCount == 1)
            await next.restore()
            #expect(next.prompt == .recovered(name: "notes.txt"))
        }
    }

    private var storedCount: Int? {
        (try? Data(contentsOf: store)).flatMap { try? JSONDecoder().decode([StoredEditSession].self, from: $0) }?.count
    }

    @Test("A session whose copy has gone is not restored, and a broken file is no obstacle")
    func nothingToRestore() async throws {
        _ = try await open()
        try FileManager.default.removeItem(at: server.file)
        let next = makeRegistry()
        await next.restore()
        #expect(next.sessions.isEmpty && next.prompt == nil)
        try Data("{".utf8).write(to: store)
        await makeRegistry().restore()
    }
}
