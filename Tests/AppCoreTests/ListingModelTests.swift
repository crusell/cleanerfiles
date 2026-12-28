import AppCore
import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

/// Reads a model's changes one by one and keeps a mirror that follows them. The baseline is read in the same step in
/// which the stream is made.
@MainActor private final class ChangeLog {
    private let stream: AsyncStream<ListingUpdate>
    private let model: ListingModel?
    private var mirror: ListingMirror

    /// Keeps the model alive, unless the test is about its release.
    init(_ model: ListingModel, keepsModel: Bool = true) {
        self.model = keepsModel ? model : nil
        mirror = ListingMirror(model.rows)
        stream = model.changes
    }

    /// The next update, after checking what must hold for every one.
    func next(sourceLocation: SourceLocation = #_sourceLocation) async throws -> ListingUpdate {
        let update = try #require(await take(), "The stream has ended", sourceLocation: sourceLocation)
        switch update.change {
        case .reset:
            mirror.reload(update.rows)
        case .inserted(let inserted):
            #expect(!inserted.isEmpty, sourceLocation: sourceLocation)
            mirror.insert(inserted, from: update.rows)
        case .refreshed(let removed, let inserted, let updated):
            #expect(!(removed.isEmpty && inserted.isEmpty && updated.isEmpty), sourceLocation: sourceLocation)
            let isExact = mirror.refresh(removed: removed, inserted: inserted, updated: updated, from: update.rows)
            #expect(isExact, sourceLocation: sourceLocation)
        case .stateChanged:
            break
        }
        #expect(mirror.matches(update.rows), "after \(update.change)", sourceLocation: sourceLocation)
        if case .partial(let count) = update.state {
            #expect(count == update.rows.entries.count, sourceLocation: sourceLocation)
        }
        return update
    }

    /// The changes up to the first update with this state, which is included.
    func changes(until state: ListingState) async throws -> [ListingChange] {
        var changes: [ListingChange] = []
        while true {
            let update = try await next()
            changes.append(update.change)
            if update.state == state {
                return changes
            }
        }
    }

    func hasEnded() async -> Bool {
        await take() == nil
    }

    private func take() async -> ListingUpdate? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next(isolation: MainActor.shared)
    }
}

/// Holds the first result that comes back from off the main actor until it is opened. Every later one passes.
@MainActor private final class CommitGate {
    private var hasParked = false
    private var isOpen = false
    private var parked: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    init(on model: ListingModel) {
        model.beforeCommit = { [self] in await pass() }
    }

    func waitUntilParked() async {
        if !hasParked {
            await withCheckedContinuation { waiter = $0 }
        }
    }

    func open() {
        isOpen = true
        parked?.resume()
        parked = nil
    }

    private func pass() async {
        guard !hasParked, !isOpen else { return }
        hasParked = true
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { parked = $0 }
    }
}

private typealias Sort = AppCore.SortDescriptor  // Foundation has one too

private let descending = Sort(key: .name, ascending: false)
private let bySize = Sort(key: .size)

/// Adds files with these names, each as many bytes long as its name.
private func add(_ names: [String], to folder: VFSPath = .root, of fileSystem: InMemoryFileSystem) async throws {
    for name in names {
        try await fileSystem.writeFile(folder.appending(name), Data(name.utf8))
    }
}

/// A file system with these files in its root. It lists them in the order of their bytes, two in each batch.
private func files(_ names: [String], batchSize: Int = 2) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(listBatchSize: batchSize)
    try await add(names, to: .root, of: fileSystem)
    return fileSystem
}

/// A listing of the root that has finished, and the log that has read all of it.
@MainActor private func loaded(
    _ fileSystem: any FileSystem, clock: ManualClock = ManualClock()
) async throws -> (model: ListingModel, log: ChangeLog) {
    let model = ListingModel(clock: clock)
    let log = ChangeLog(model)
    model.list(.root, on: fileSystem)
    _ = try await log.changes(until: .loaded)
    return (model, log)
}

/// The states in which a listing can lose its connection.
enum ListingPhase: CaseIterable, Sendable {
    case loading, partial, loaded
}

/// A listing of the files a, b and c, all in one batch, brought to a state. `list` is the listing that can still fail:
/// a refresh in `loaded`.
@MainActor private func listing(
    in phase: ListingPhase
) async throws -> (model: ListingModel, log: ChangeLog, files: ListingFileSystem, list: Int, names: [String]) {
    let files = ListingFileSystem(try await files(["a", "b", "c"], batchSize: 3))
    let model = ListingModel(clock: ManualClock())
    let log = ChangeLog(model)
    model.list(.root, on: files)
    #expect(try await log.next().state == .loading)
    switch phase {
    case .loading:
        return (model, log, files, 1, [])
    case .partial:
        files.release()
        #expect(try await log.next().state == .partial(count: 3))
        return (model, log, files, 1, ["a", "b", "c"])
    case .loaded:
        files.release(2)
        _ = try await log.changes(until: .loaded)
        model.refresh()
        #expect(try await log.next().isRefreshing)
        return (model, log, files, 2, ["a", "b", "c"])
    }
}

@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
@MainActor struct Unit_App_ListingModel {
    // MARK: - States

    @Test("A listing goes from idle through loading and partial to loaded")
    func lifecycle() async throws {
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        #expect(model.state == .idle)
        #expect(model.entries.isEmpty && model.order.isEmpty && !model.isRefreshing)

        model.list(.root, on: try await files(["b", "a", ".c"], batchSize: 3))
        #expect(model.state == .loading)
        var update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == .loading)

        update = try await log.next()
        #expect(update.change == .inserted([0, 1]))
        #expect(update.state == .partial(count: 3), "Hidden entries count")
        #expect(update.rows.names == ["a", "b"])

        update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == .loaded)
        #expect(model.state == .loaded)
        #expect(model.rows.names == ["a", "b"])
        #expect(model.entries.count == 3)
        #expect(model.order == update.rows.order)
    }

    @Test("A file system given batches lists exactly those batches, in that order")
    func givenBatches() async throws {
        let batches = [["b"], ["c", "a"]].map { batch in
            batch.map { Entry(name: name($0), kind: .file, isHidden: false, backendSpecific: [:]) }
        }
        let files = ListingFileSystem(try await files(["x"]), batches: batches)
        files.release(3)
        var listed: [[Entry]] = []
        for try await batch in files.list(.root) {
            listed.append(batch)
        }
        #expect(listed == batches)
    }

    @Test("A file system told to trap stops the process at the next call, and names it")
    func trapping() async {
        let result = await #expect(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            let files = ListingFileSystem(InMemoryFileSystem())
            files.trapFromNowOn()
            _ = try await files.stat(.root, followSymlinks: true)
        }
        let message = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(message.contains("stat(_:followSymlinks:) was called after trapFromNowOn()"), "\(message)")
    }

    @Test("An empty folder goes from loading to loaded, and an empty batch is no first batch")
    func emptyFolder() async throws {
        let files = ListingFileSystem(InMemoryFileSystem())
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        model.list(.root, on: files)
        #expect(try await log.next().state == .loading)
        files.releaseEmptyBatch()
        await files.waitUntilAsked(forBatch: 2)
        #expect(model.state == .loading)
        files.release()
        let update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == .loaded)
    }

    @Test("A folder that cannot be read is an error, and a refresh then lists it again")
    func denied() async throws {
        let fileSystem = InMemoryFileSystem()
        let folder = try location("private").path
        try await fileSystem.createDirectory(folder)
        await fileSystem.deny(folder)
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        let failed = ListingState.error(.permissionDenied(folder))
        model.list(folder, on: fileSystem)
        #expect(try await log.changes(until: failed) == [.stateChanged, .stateChanged])

        model.refresh()
        #expect(model.state == .loading)
        #expect(!model.isRefreshing)
        #expect(try await log.changes(until: failed) == [.stateChanged, .stateChanged])
    }

    @Test(
        "A failure keeps the rows that are shown", arguments: ListingPhase.allCases,
        [
            (VFSError.timedOut, ListingState.error(.timedOut)),
            (.connectionLost, .disconnected(.failed(.connectionLost))),
            (.connectionRefused, .disconnected(.failed(.connectionRefused))),
            (.hostNotFound("a.test"), .disconnected(.failed(.hostNotFound("a.test")))),
        ])
    func failure(in phase: ListingPhase, _ failure: (error: VFSError, state: ListingState)) async throws {
        let (model, log, files, list, names) = try await listing(in: phase)
        files.fail(failure.error, list: list)
        let update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == failure.state)
        #expect(!update.isRefreshing)
        #expect(update.rows.names == names)
        #expect(model.state == failure.state)
    }

    @Test("An error of another type becomes VFSError.other with cleaned text")
    func foreignError() async throws {
        let (_, log, files, _, _) = try await listing(in: .loading)
        let text = "Text\u{1B}"
        files.fail(NSError(domain: "Test", code: 7, userInfo: [NSLocalizedDescriptionKey: text]))
        let cleaned = VFSError.other(domain: "Test", code: 7, message: ServerText.cleaned(text))
        #expect(try await log.next().state == .error(cleaned))
    }

    // MARK: - Connection

    @Test("A lost connection stops the read, and once it is back the folder is listed from scratch")
    func reconnection() async throws {
        let (model, log, files, _, _) = try await listing(in: .partial)
        model.connectionStateChanged(.reconnecting(attempt: 1))
        await files.waitUntilCancelled()
        var update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == .disconnected(.failed(.connectionLost)))
        #expect(update.rows.names == ["a", "b", "c"])

        model.connectionStateChanged(.connecting)
        #expect(model.state == .disconnected(.failed(.connectionLost)))
        #expect(files.listCount == 1)

        try await add(["d"], of: files.base)
        model.connectionStateChanged(.connected)
        #expect(files.listCount == 2)
        update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.state == .loading)
        #expect(update.rows.entries.isEmpty)
        files.release(3, ofList: 2)
        #expect(try await log.next().change == .inserted([0, 1, 2]), "Without a wait for the old cooldown")
    }

    @Test("The pool's state disconnects a listing in every phase", arguments: ListingPhase.allCases)
    func disconnected(in phase: ListingPhase) async throws {
        let (model, log, files, list, names) = try await listing(in: phase)
        await files.waitUntilAsked(forBatch: phase == .partial ? 2 : 1, ofList: list)
        model.connectionStateChanged(.disconnected(.requested))
        await files.waitUntilCancelled(list: list)
        var update = try await log.next()
        #expect(update.state == .disconnected(.requested))
        #expect(!update.isRefreshing)
        #expect(update.rows.names == names)

        model.connectionStateChanged(.disconnected(.idle))
        update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.state == .disconnected(.idle))
        #expect(model.rows.names == names)
    }

    @Test("Idle and failed listings ignore the connection")
    func ignoredConnectionStates() async throws {
        let states: [ConnectionState] = [
            .connecting, .connected, .reconnecting(attempt: 1), .disconnected(.engineRestarted),
        ]
        let idle = ListingModel(clock: ManualClock())
        states.forEach(idle.connectionStateChanged)
        #expect(idle.state == .idle)

        let (model, log, files, _, _) = try await listing(in: .loading)
        files.fail(VFSError.timedOut)
        #expect(try await log.next().state == .error(.timedOut))
        states.forEach(model.connectionStateChanged)
        #expect(model.state == .error(.timedOut))
        #expect(files.listCount == 1)
    }

    @Test("A sort that is chosen just before the connection is lost still applies")
    func sortSurvivesDisconnection() async throws {
        let (model, log) = try await loaded(try await files(["a", "b"]))
        let gate = CommitGate(on: model)
        model.arrangement.sort = descending
        await gate.waitUntilParked()
        model.connectionStateChanged(.disconnected(.requested))
        gate.open()
        #expect(try await log.next().change == .stateChanged)
        let update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.state == .disconnected(.requested))
        #expect(update.rows.names == ["b", "a"])
    }

    // MARK: - Batches

    @Test("The first batch is applied at once, later ones together after 50 ms")
    func coalescing() async throws {
        let clock = ManualClock()
        let files = ListingFileSystem(try await files(["1", "10", "11", "2", "20", "3"]))
        let model = ListingModel(clock: clock)
        let log = ChangeLog(model)
        model.list(.root, on: files)
        #expect(try await log.next().state == .loading)

        files.release()
        var update = try await log.next()
        #expect(update.change == .inserted([0, 1]))
        #expect(update.rows.names == ["1", "10"])

        await clock.waitForSleeper()
        files.release()
        await files.waitUntilAsked(forBatch: 3)
        clock.advance(by: .milliseconds(49))
        #expect(clock.sleeperCount == 1)
        files.release()
        await files.waitUntilAsked(forBatch: 4)
        #expect(model.state == .partial(count: 2))
        clock.advance(by: .milliseconds(1))
        update = try await log.next()
        #expect(update.change == .inserted([1, 2, 4, 5]))
        #expect(update.rows.names == ["1", "2", "3", "10", "11", "20"])
        #expect(update.state == .partial(count: 6))

        files.release()
        #expect(try await log.next().state == .loaded)
    }

    @Test("A stream that ends during the cooldown is loaded only after its last rows")
    func endDuringCooldown() async throws {
        let clock = ManualClock()
        let model = ListingModel(clock: clock)
        let log = ChangeLog(model)
        model.list(.root, on: try await files(["a", "b", "c"]))
        #expect(try await log.next().state == .loading)
        #expect(try await log.next().state == .partial(count: 2))
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(50))
        #expect(try await log.changes(until: .loaded) == [.inserted([2]), .stateChanged])
    }

    @Test("A new listing does not wait for the cooldown of the old one")
    func listDuringCooldown() async throws {
        let clock = ManualClock()
        let base = try await files(["a", "b", "c"])
        let folder = try location("folder").path
        try await base.createDirectory(folder)
        try await add(["x", "y"], to: folder, of: base)
        let files = ListingFileSystem(base)
        let model = ListingModel(clock: clock)
        let log = ChangeLog(model)
        model.list(.root, on: files)
        files.release()
        #expect(try await log.changes(until: .partial(count: 2)) == [.stateChanged, .inserted([0, 1])])
        await clock.waitForSleeper()
        files.release()
        await files.waitUntilAsked(forBatch: 3)

        model.list(folder, on: files)
        await files.waitUntilCancelled()
        files.release(2, ofList: 2)
        var update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.state == .loading)
        update = try await log.next()
        #expect(update.change == .inserted([0, 1]))
        #expect(update.rows.names == ["x", "y"])
        #expect(try await log.next().state == .loaded)
        #expect(model.rows.names == ["x", "y"])
    }

    @Test(
        "The published indexes alone reproduce the order, also for a consumer that starts late",
        arguments: [Sort(), descending, bySize])
    func mirror(sort: AppCore.SortDescriptor) async throws {
        let clock = ManualClock()
        // Hidden names, and digits whose byte order is not their natural order.
        let names = (0..<60).map { ($0 % 7 == 0 ? "." : "") + "\($0 % 3 == 0 ? "File" : "file") \($0 * 7)" }
        let files = ListingFileSystem(try await files(names, batchSize: 4))
        let model = ListingModel(clock: clock)
        model.arrangement.sort = sort
        let log = ChangeLog(model)
        let late = ChangeLog(model)
        model.list(.root, on: files)
        var changes = [try await log.next().change]
        for _ in 0..<15 {
            files.release()
            changes.append(try await log.next().change)
            await clock.waitForSleeper()
            clock.advance(by: .milliseconds(50))
        }
        files.release()
        changes.append(try await log.next().change)
        #expect(model.state == .loaded)
        #expect(model.entries.count == 60)
        #expect(model.order.count == 51)
        #expect(!changes.contains(.reset))
        #expect(try await late.changes(until: .loaded) == changes)
    }

    // MARK: - Arrangement

    @Test("Hidden files, sort, folders first and filter change the rows without another listing")
    func arrangement() async throws {
        let base = try await files([".hidden", "a", "bbb"])
        try await base.createDirectory(location("cc").path)
        let files = ListingFileSystem(base)
        files.release(3)
        let clock = ManualClock()
        let model = ListingModel(clock: clock)
        let log = ChangeLog(model)
        model.list(.root, on: files)
        _ = try await log.changes(until: .partial(count: 2))
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(50))
        _ = try await log.changes(until: .loaded)
        #expect(model.rows.names == ["cc", "a", "bbb"])

        let steps: [(change: (inout ListingArrangement) -> Void, names: [String])] = [
            ({ $0.showsHiddenFiles = true }, ["cc", ".hidden", "a", "bbb"]),
            ({ $0.sort = descending }, ["cc", "bbb", "a", ".hidden"]),
            ({ $0.foldersFirst = false }, ["cc", "bbb", "a", ".hidden"]),
            ({ $0.sort = Sort() }, [".hidden", "a", "bbb", "cc"]),
            ({ $0.filter = "b" }, ["bbb"]),
            ({ $0.showsHiddenFiles = false }, ["bbb"]),
            ({ $0.filter = nil }, ["a", "bbb", "cc"]),
        ]
        for step in steps {
            step.change(&model.arrangement)
            let update = try await log.next()
            #expect(update.change == .reset)
            #expect(update.state == .loaded)
            #expect(update.rows.names == step.names)
        }
        #expect(files.listCount == 1)
    }

    @Test("A new sort does not wait for the cooldown")
    func sortDuringCooldown() async throws {
        let (model, log, _, _, _) = try await listing(in: .partial)
        model.arrangement.sort = descending
        let update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.state == .partial(count: 3))
        #expect(update.rows.names == ["c", "b", "a"])
    }

    @Test("An arrangement that is set before the listing is used from the first batch")
    func arrangementBeforeListing() async throws {
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        model.arrangement.sort = descending
        model.list(.root, on: try await files(["a", "b"]))
        #expect(try await log.changes(until: .loaded) == [.stateChanged, .inserted([0, 1]), .stateChanged])
        #expect(model.rows.names == ["b", "a"])
    }

    // MARK: - Refresh

    @Test("A refresh keeps the rows until it is complete and is one change")
    func refresh() async throws {
        let files = ListingFileSystem(try await files(["a", "b", "c"], batchSize: 3))
        files.release(2)
        let (model, log) = try await loaded(files)
        try await files.base.remove(location("a").path)
        try await files.base.remove(location("b").path)
        try await files.base.writeFile(location("b").path, Data(count: 9))
        try await add(["d", "e"], of: files.base)

        model.refresh()
        #expect(model.state == .loaded)
        #expect(model.isRefreshing)
        var update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(update.isRefreshing)
        files.release(2, ofList: 2)
        await files.waitUntilAsked(forBatch: 3, ofList: 2)
        #expect(model.rows.names == ["a", "b", "c"])
        #expect(model.isRefreshing)

        files.release(ofList: 2)
        update = try await log.next()
        #expect(update.change == .refreshed(removed: [0], inserted: [2, 3], updated: [0]))
        #expect(update.state == .loaded)
        #expect(!update.isRefreshing)
        #expect(update.rows.names == ["b", "c", "d", "e"])
    }

    @Test("A refresh that changes no row only ends")
    func refreshWithoutChanges() async throws {
        let (model, log) = try await loaded(try await files(["a", "b"]))
        model.refresh()
        #expect(try await log.next().isRefreshing)
        let update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(!update.isRefreshing)
    }

    @Test("A refresh that changes more than 5,000 rows is a reset", arguments: [5_000, 5_001])
    func largeRefresh(count: Int) async throws {
        let fileSystem = try await files(["a"], batchSize: 1_000)
        let (model, log) = try await loaded(fileSystem)
        for index in 0..<count {
            try await fileSystem.createDirectory(location("folder \(index)").path)
        }
        model.refresh()
        #expect(try await log.next().isRefreshing)
        let update = try await log.next()
        let inserted = ListingChange.refreshed(removed: [], inserted: IndexSet(0..<count), updated: [])
        #expect(update.change == (count > 5_000 ? .reset : inserted))
        #expect(!update.isRefreshing)
        #expect(update.rows.order.count == count + 1)
    }

    @Test("A refresh that is asked for during a read runs once after it")
    func refreshDuringRead() async throws {
        let files = ListingFileSystem(try await files(["a", "b"]))
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        model.list(.root, on: files)
        model.refresh()
        model.refresh()
        #expect(!model.isRefreshing)
        #expect(files.listCount == 1)
        files.release(2)
        #expect(try await log.changes(until: .loaded) == [.stateChanged, .inserted([0, 1]), .stateChanged])
        #expect(try await log.next().isRefreshing)
        #expect(files.listCount == 2)

        // During a refresh too.
        model.refresh()
        #expect(files.listCount == 2)
        files.release(2, ofList: 2)
        #expect(try await !log.next().isRefreshing)
        #expect(try await log.next().isRefreshing)
        #expect(files.listCount == 3)
        files.release(2, ofList: 3)
        #expect(try await !log.next().isRefreshing)
        #expect(!model.isRefreshing)
        #expect(files.listCount == 3)
    }

    @Test("A refresh of an idle listing does nothing")
    func refreshWhenIdle() {
        let model = ListingModel(clock: ManualClock())
        model.refresh()
        #expect(model.state == .idle)
        #expect(!model.isRefreshing)
    }

    @Test("A refresh of a disconnected server keeps the rows, and one of a local folder lists again")
    func refreshWhenDisconnected() async throws {
        let server = FileSystemID.connection(ConnectionID())
        let archive = FileSystemID.archive(container: Location(fileSystem: server, path: try .root.appending("a.zip")))
        for (id, listCount) in [(server, 1), (archive, 1), (.local, 2)] {
            let base = InMemoryFileSystem(id: id)
            try await base.writeFile(.root.appending(name("a")), Data())
            let files = ListingFileSystem(base)
            files.release()
            let model = ListingModel(clock: ManualClock())
            let log = ChangeLog(model)
            model.list(.root, on: files)
            _ = try await log.changes(until: .partial(count: 1))
            files.fail(VFSError.connectionLost)
            _ = try await log.changes(until: .disconnected(.failed(.connectionLost)))
            model.refresh()
            #expect(files.listCount == listCount)
            #expect(model.rows.names == (id == .local ? [] : ["a"]))
        }
    }

    @Test("Reload lists a disconnected server again")
    func reloadWhenDisconnected() async throws {
        let files = ListingFileSystem(InMemoryFileSystem(id: .connection(ConnectionID())))
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        model.list(.root, on: files)
        files.fail(VFSError.connectionLost)
        _ = try await log.changes(until: .disconnected(.failed(.connectionLost)))
        model.reload()
        #expect(model.state == .loading)
        #expect(files.listCount == 2)
    }

    // MARK: - Stale results

    @Test("A batch that was merged under the old sort is merged again under the new one")
    func staleAppend() async throws {
        let clock = ManualClock()
        let files = ListingFileSystem(try await files(["a", "b", "c", "d"]))
        let model = ListingModel(clock: clock)
        let log = ChangeLog(model)
        model.list(.root, on: files)
        files.release()
        #expect(try await log.changes(until: .partial(count: 2)) == [.stateChanged, .inserted([0, 1])])
        await clock.waitForSleeper()
        let gate = CommitGate(on: model)
        files.release(2)
        await files.waitUntilAsked(forBatch: 3)
        clock.advance(by: .milliseconds(50))
        await gate.waitUntilParked()
        model.arrangement.sort = descending
        gate.open()

        var update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.rows.names == ["b", "a"])
        update = try await log.next()
        #expect(update.change == .inserted([0, 1]))
        #expect(update.rows.names == ["d", "c", "b", "a"])
        #expect(try await log.next().state == .loaded)
    }

    @Test("The first batch, merged under the old sort, is merged again under the new one")
    func staleFirstAppend() async throws {
        let model = ListingModel(clock: ManualClock())
        let gate = CommitGate(on: model)
        let log = ChangeLog(model)
        model.list(.root, on: try await files(["a", "b"]))
        await gate.waitUntilParked()
        model.arrangement.sort = descending
        gate.open()
        #expect(try await log.next().state == .loading)
        let update = try await log.next()
        #expect(update.change == .inserted([0, 1]))
        #expect(update.rows.names == ["b", "a"])
        #expect(try await log.next().state == .loaded)
    }

    @Test("Of two sorts in a row only the last one is published")
    func staleSort() async throws {
        let (model, log) = try await loaded(try await files(["a", "ccc", "bb"], batchSize: 3))
        let gate = CommitGate(on: model)
        model.arrangement.sort = descending
        await gate.waitUntilParked()
        model.arrangement.sort = Sort(key: .size, ascending: true)
        model.arrangement.filter = "c"
        gate.open()
        let update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.rows.names == ["ccc"])
        #expect(model.entries.count == 3)
    }

    @Test("A batch of the old folder never reaches the new one")
    func staleListing() async throws {
        let base = try await files(["a", "b"])
        let folder = try location("folder").path
        try await base.createDirectory(folder)
        try await add(["x", "y"], to: folder, of: base)
        let model = ListingModel(clock: ManualClock())
        let gate = CommitGate(on: model)
        let log = ChangeLog(model)
        model.list(.root, on: base)
        await gate.waitUntilParked()
        model.list(folder, on: base)
        #expect(
            try await log.changes(until: .loaded) == [.stateChanged, .stateChanged, .inserted([0, 1]), .stateChanged])

        // The old result comes back when the new listing has finished. It would show before the end of the refresh.
        gate.open()
        model.refresh()
        #expect(try await log.next().isRefreshing)
        let update = try await log.next()
        #expect(update.change == .stateChanged)
        #expect(!update.isRefreshing)
        #expect(update.rows.names == ["x", "y"])
        #expect(update.rows.entries.count == 2)
    }

    @Test("A batch that comes back after stop is dropped")
    func staleAfterStop() async throws {
        let base = try await files(["a", "b"])
        let model = ListingModel(clock: ManualClock())
        let gate = CommitGate(on: model)
        let log = ChangeLog(model)
        model.list(.root, on: base)
        await gate.waitUntilParked()
        model.stop()
        gate.open()
        #expect(try await log.changes(until: .idle) == [.stateChanged, .stateChanged])

        let other = try await files(["x", "y"])
        #expect(model.state == .idle)
        #expect(model.entries.isEmpty)
        model.list(.root, on: other)
        #expect(try await log.changes(until: .loaded) == [.stateChanged, .inserted([0, 1]), .stateChanged])
        #expect(model.rows.names == ["x", "y"])
    }

    @Test("A refresh that was compared under the old sort is compared again under the new one")
    func staleRefresh() async throws {
        let fileSystem = try await files(["a", "b"])
        let (model, log) = try await loaded(fileSystem)
        try await add(["c"], of: fileSystem)
        let gate = CommitGate(on: model)
        model.refresh()
        #expect(try await log.next().isRefreshing)
        await gate.waitUntilParked()
        model.arrangement.sort = descending
        gate.open()

        var update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.isRefreshing)
        #expect(update.rows.names == ["b", "a"])
        update = try await log.next()
        #expect(update.change == .refreshed(removed: [], inserted: [0], updated: []))
        #expect(!update.isRefreshing)
        #expect(update.rows.names == ["c", "b", "a"])
    }

    // MARK: - Consumers, stop and release

    @Test("A consumer that is cancelled leaves the others and its replacement alone")
    func replacedConsumer() async throws {
        let model = ListingModel(clock: ManualClock())
        let log = ChangeLog(model)
        let stream = model.changes
        let consumer = Task {
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value
        let replacement = ChangeLog(model)

        model.list(.root, on: try await files(["a", "b"]))
        let expected: [ListingChange] = [.stateChanged, .inserted([0, 1]), .stateChanged]
        #expect(try await log.changes(until: .loaded) == expected)
        #expect(try await replacement.changes(until: .loaded) == expected)
    }

    @Test("Stop cancels the stream in flight and clears the rows")
    func stop() async throws {
        let (model, log, files, _, _) = try await listing(in: .partial)
        await files.waitUntilAsked(forBatch: 2)
        model.stop()
        await files.waitUntilCancelled()
        let update = try await log.next()
        #expect(update.change == .reset)
        #expect(update.state == .idle)
        #expect(model.state == .idle)
        #expect(model.entries.isEmpty)
        model.refresh()
        #expect(files.listCount == 1)
    }

    @Test("Releasing the model cancels the stream and the cooldown, and ends the changes")
    func release() async throws {
        let clock = ManualClock()
        let files = ListingFileSystem(try await files(["a", "b"]))
        var model: ListingModel? = ListingModel(clock: clock)
        weak let released = model
        let log = ChangeLog(try #require(model), keepsModel: false)
        model?.list(.root, on: files)
        files.release()
        #expect(try await log.changes(until: .partial(count: 2)) == [.stateChanged, .inserted([0, 1])])
        await clock.waitForSleeper()
        await files.waitUntilAsked(forBatch: 2)

        model = nil
        #expect(released == nil)
        await files.waitUntilCancelled()
        #expect(clock.sleeperCount == 0)
        #expect(await log.hasEnded())
    }

    @Test("A result on its way does not keep the model alive")
    func releaseWhileParked() async throws {
        var model: ListingModel? = ListingModel(clock: ManualClock())
        weak let released = model
        let gate = CommitGate(on: try #require(model))
        let log = ChangeLog(try #require(model), keepsModel: false)
        model?.list(.root, on: try await files(["a", "b"]))
        #expect(try await log.next().state == .loading)
        await gate.waitUntilParked()
        model = nil
        #expect(released == nil)
        gate.open()
        #expect(await log.hasEnded())
    }
}
