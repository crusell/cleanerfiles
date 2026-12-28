import AppCore
import EngineProtocol
import Foundation
import InMemoryFS
import LocalFS
import Observation
import Synchronization
import TestSupport
import Testing
import VFS

// MARK: - Waiting

/// The first value that matches, the present one included.
@discardableResult
@MainActor func observed<Value: Sendable>(
    _ read: @escaping @MainActor @Sendable () -> Value, where isMet: (Value) -> Bool
) async throws -> Value {
    var match: Value?
    for await value in Observations(read) where isMet(value) {
        match = value
        break
    }
    return try #require(match)
}

/// Lets everything run that waits for the main actor now.
@MainActor private func mainActorTurn() async {
    await Task {}.value
}

/// Holds up whoever waits, also when it is cancelled, as a call that blocks does. For one waiter.
private final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func open() { continuation.finish() }

    func wait() async {
        await Task { [stream] in for await _ in stream {} }.value
    }
}

/// Every summary that a pane has had, in order.
@MainActor private final class SummaryHistory {
    private var past: [PaneSummary] = []
    private let folder: PaneFolder

    var all: [PaneSummary] { past + [folder.summary] }

    init(_ folder: PaneFolder) {
        self.folder = folder
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = folder.summary
        } onChange: { [weak self] in
            // Called before the property gets its new value.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.past.append(self.folder.summary)
                self.observe()
            }
        }
    }
}

// MARK: - A system that does what the test says

private final class FakeWatch: Sendable {
    private final class Token: Sendable {
        let onEnd: @Sendable () -> Void
        init(_ onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }
        deinit { onEnd() }
    }

    let path: VFSPath
    private let asked = Recorder<Void>()
    private let ends = Recorder<Void>()
    private let source = AsyncStream.makeStream(of: DirectoryChange.self)

    init(_ path: VFSPath) { self.path = path }

    var hasEnded: Bool { !ends.values.isEmpty }

    /// Ends when its consumer is cancelled and when nobody holds it any more.
    var changes: AsyncStream<DirectoryChange> {
        let token = Token { [ends] in ends.append(()) }
        return AsyncStream { [asked, stream = source.stream] in
            _ = token
            asked.append(())
            for await change in stream { return change }
            return nil
        } onCancel: { [ends] in
            ends.append(())
        }
    }

    /// Returns when the pane has dealt with the change.
    func send(_ change: DirectoryChange) async throws {
        try await waitUntil { [asked] in !asked.values.isEmpty }
        let count = asked.values.count
        source.continuation.yield(change)
        try await waitUntil { [asked] in asked.values.count > count }
    }

    /// The last change: the pane does not ask for another.
    func sendRootChanged() { source.continuation.yield(.rootChanged) }
}

private final class FakeSystem: Sendable {
    struct Setup {
        var polls = false
        var watchError: VFSError?
        var watchGates: [VFSPath: Gate] = [:]
        var whereabouts = FolderBookmark.Whereabouts.unchanged
        var locateGate: Gate?
        var isPrivacyDenial = false
        var privacyGate: Gate?
    }

    let asked = Recorder<VFSPath>()
    let watches = Recorder<FakeWatch>()
    let located = Recorder<Void>()
    let volumes = AsyncStream.makeStream(of: [VFSPath: String].self)
    private let setup = Mutex(Setup())

    func set(_ change: (inout Setup) -> Void) { setup.withLock { change(&$0) } }

    private var current: Setup { setup.withLock { $0 } }

    func services(_ fileSystem: any FileSystem, home: VFSPath) -> FolderServices {
        FolderServices(
            fileSystem: { $0 == fileSystem.id ? fileSystem : nil },
            watch: { [self] path in
                asked.append(path)
                await current.watchGates[path]?.wait()
                if let error = current.watchError { throw error }
                let watch = FakeWatch(path)
                let changes = watch.changes
                watches.append(watch)
                return FolderWatch(changes: changes, polls: current.polls) { [self] in
                    located.append(())
                    await current.locateGate?.wait()
                    return current.whereabouts
                }
            },
            volumes: { [volumes] in volumes.stream },
            isPrivacyDenial: { [self] _ in
                await current.privacyGate?.wait()
                return current.isPrivacyDenial
            },
            homeFolder: home)
    }

    /// The watch with this number, from 1, once there is one.
    func watch(_ number: Int) async throws -> FakeWatch {
        try await waitUntil { [watches] in watches.values.count >= number }
        return watches.values[number - 1]
    }
}

/// `ListingFileSystem` with free space and other names.
private struct FakeFileSystem: FileSystem {
    let files: ListingFileSystem
    var space: @Sendable (VFSPath) throws -> UInt64 = { _ in throw VFSError.unsupported(operation: "freeSpace") }
    var name: (@Sendable (String) throws -> FileName)?

    var id: FileSystemID { files.id }
    func capabilities(at path: VFSPath) async throws -> Capabilities { try await files.capabilities(at: path) }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { files.list(directory) }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await files.stat(path, followSymlinks: followSymlinks)
    }
    func makeName(_ display: String) async throws -> FileName {
        if let name { try name(display) } else { try await files.makeName(display) }
    }
    func freeSpace(at path: VFSPath) async throws -> UInt64 { try space(path) }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await files.openRead(path, offset: offset)
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await files.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws { try await files.createDirectory(path) }
    func remove(_ path: VFSPath) async throws { try await files.remove(path) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await files.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await files.setAttributes(path, changes)
    }
}

func path(_ components: String...) throws -> VFSPath {
    try VFSPath(components: components.map(name))
}

/// A window whose first pane is followed. The tree is /a with x (1 byte), y (2 bytes) and .hidden, /a/b with z, /c with
/// w, /empty and /home with h. Every listing waits for the test, and so does the clock.
@MainActor private struct TestPane {
    let files: ListingFileSystem
    let system = FakeSystem()
    let clock = ManualClock()
    let window: WindowModel
    let folder: PaneFolder

    var tab: TabModel { folder.tab }

    init(
        at components: String..., in id: FileSystemID = .local, batches: [[Entry]]? = nil,
        setup: (inout FakeSystem.Setup) -> Void = { _ in },
        fileSystem: (ListingFileSystem) -> any FileSystem = { $0 },
        window prepare: (WindowModel) -> Void = { _ in }
    ) async throws {
        let base = InMemoryFileSystem(id: id)
        for folder in [["a"], ["a", "b"], ["c"], ["empty"], ["home"]] {
            try await base.createDirectory(VFSPath(components: folder.map(name)))
        }
        for (file, size) in [
            (["a", "x"], 1), (["a", "y"], 2), (["a", ".hidden"], 4), (["a", "b", "z"], 8), (["c", "w"], 16),
            (["home", "h"], 32),
        ] {
            try await base.writeFile(VFSPath(components: file.map(name)), Data(count: size))
        }
        files = ListingFileSystem(base, batches: batches)
        let location = Location(fileSystem: id, path: try VFSPath(components: components.map(name)))
        window = WindowModel(first: Self.pane(location), second: Self.pane(location))
        prepare(window)
        system.set(setup)
        folder = PaneFolder(
            window: window, side: .first,
            services: system.services(fileSystem(files), home: try path("home")), clock: clock)
    }

    private static func pane(_ location: Location) -> PaneModel {
        PaneModel(tab: tab(location))
    }

    static func tab(_ location: Location) -> TabModel {
        TabModel(location: location, listing: ListingModel(clock: ManualClock()))
    }

    /// Lets the listing with this number run to its end.
    func finish(_ list: Int) { files.release(3, ofList: list) }

    @discardableResult
    func shows(_ state: PaneState) async throws -> PaneSummary {
        try await summary { $0.state == state }
    }

    @discardableResult
    func summary(where isMet: (PaneSummary) -> Bool) async throws -> PaneSummary {
        try await observed({ [folder] in folder.summary }, where: isMet)
    }

    /// The first listing, complete.
    func load() async throws {
        await files.waitUntilAsked(forBatch: 1)
        finish(1)
        try await shows(.content)
    }

    /// A refresh that has started already, up to its end.
    func finishRefresh(_ list: Int, taking duration: Duration = .zero) async throws {
        await files.waitUntilAsked(forBatch: 1, ofList: list)
        try await shows(.refreshing)
        clock.advance(by: duration)
        finish(list)
        try await shows(.content)
    }

    func navigate(_ components: String...) throws {
        tab.navigate(
            to: Location(fileSystem: tab.location.fileSystem, path: try VFSPath(components: components.map(name))))
    }

    func arrives(at path: VFSPath) async throws {
        try await observed({ [folder] in folder.tab.location.path }, where: { $0 == path })
    }
}

@MainActor
@Suite(.tags(.unit, .app), .serialized, .timeLimit(.minutes(1)))
struct Unit_App_PaneFolder {
    // MARK: - Showing a folder

    @Test("The watcher runs before the listing starts, and a watcher that fails does not stop the listing")
    func watcherFirst() async throws {
        let a = try path("a")
        let gate = Gate()
        let pane = try await TestPane(at: "a") { $0.watchGates[a] = gate }
        try await waitUntil { [system = pane.system] in system.asked.values == [a] }
        await mainActorTurn()
        #expect(pane.files.listCount == 0)
        #expect(pane.folder.watchedFolder == nil)

        gate.open()
        try await pane.load()
        #expect(pane.folder.watchedFolder == a)
        #expect(pane.folder.summary.itemCount == 3)
        try await observed({ [tab = pane.tab] in tab.capabilities }, where: { $0 == .inMemoryDefault })

        let unwatched = try await TestPane(at: "a") { $0.watchError = .notFound(a) }
        try await unwatched.load()
        #expect(unwatched.folder.watchedFolder == nil)
    }

    @Test("A watcher that comes after its folder was left is stopped")
    func lateWatcher() async throws {
        let (a, c) = (try path("a"), try path("c"))
        let gate = Gate()
        let pane = try await TestPane(at: "a") { $0.watchGates[a] = gate }
        try await waitUntil { [system = pane.system] in system.asked.values == [a] }
        try pane.navigate("c")
        try await pane.load()
        #expect(pane.folder.watchedFolder == c)

        gate.open()
        let late = try await pane.system.watch(2)
        #expect(late.path == a)
        try await waitUntil { late.hasEnded }
        #expect(pane.folder.watchedFolder == c)
        #expect(try await !pane.system.watch(1).hasEnded)
        #expect(pane.files.listCount == 1)
    }

    @Test("A place that is not known yet holds up neither this listing nor the next folder")
    func locateWithoutAnswer() async throws {
        let pane = try await TestPane(at: "a") { $0.locateGate = Gate() }
        try await pane.load()
        let watch = try await pane.system.watch(1)
        try await watch.send(.changed)
        try await pane.finishRefresh(2)

        watch.sendRootChanged()
        try await waitUntil { [system = pane.system] in !system.located.values.isEmpty }
        try pane.navigate("c")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 3)
        pane.finish(3)
        try await pane.summary { $0.state == .content && $0.itemCount == 1 }
        #expect(pane.folder.watchedFolder == (try path("c")))
    }

    @Test("A navigation to the same folder lists it again")
    func sameFolder() async throws {
        let pane = try await TestPane(at: "a")
        try await pane.load()
        try pane.navigate("a")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        try await pane.shows(.loading)
        pane.finish(2)
        try await pane.shows(.content)
        #expect(try await pane.system.watch(1).hasEnded)
        #expect(try await !pane.system.watch(2).hasEnded)
    }

    @Test("A file system that nobody knows leaves the listing idle")
    func unknownFileSystem() async throws {
        let pane = try await TestPane(at: "a")
        try await pane.load()
        pane.tab.navigate(to: try location("a", in: .connection(ConnectionID())))
        try await pane.shows(.notConnected)
        await mainActorTurn()
        #expect(pane.tab.listing.state == .idle)
        #expect(pane.folder.watchedFolder == nil)
        #expect(pane.files.listCount == 1)
    }

    @Test("A background tab and a hidden pane have no watcher, their read goes on, and they refresh when they are back")
    func hidden() async throws {
        let a = try path("a")
        let pane = try await TestPane(at: "a")
        await pane.files.waitUntilAsked(forBatch: 1)
        let first = pane.tab
        pane.folder.pane.addTab(TestPane.tab(try location("c")))
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        #expect(try await pane.system.watch(1).hasEnded)
        let changes = first.listing.changes
        pane.finish(1)
        try await shownNames(changes) { $0.state == .loaded }
        pane.finish(2)
        try await pane.summary { $0.state == .content && $0.itemCount == 1 }

        pane.folder.pane.selectTab(at: 0)
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 3)
        #expect(pane.folder.watchedFolder == a)
        try await pane.finishRefresh(3)

        pane.window.layout = .single
        pane.window.activePane = .second
        try await waitUntil { [system = pane.system] in system.watches.values.allSatisfy(\.hasEnded) }
        #expect(pane.folder.watchedFolder == nil)
        #expect(pane.tab.listing.state == .loaded)
        pane.clock.advance(by: .milliseconds(250))
        pane.window.activePane = .first
        try await pane.finishRefresh(4)
        #expect(pane.folder.watchedFolder == a)
        #expect(pane.system.asked.values == [a, try path("c"), a, a])
    }

    // MARK: - When it refreshes

    @Test("Changes that come together make one refresh, after 0.25 s or twice the time of the last one")
    func joinedChanges() async throws {
        let pane = try await TestPane(at: "a")
        try await pane.load()
        let watch = try await pane.system.watch(1)
        try await watch.send(.changed)
        #expect(pane.files.listCount == 2, "The first change after a pause refreshes at once")
        try await pane.finishRefresh(2)

        for change in [DirectoryChange.changed, .needsFullListing, .changed] {
            try await watch.send(change)
        }
        #expect(pane.files.listCount == 2)
        await pane.clock.waitForSleeper()
        pane.clock.advance(by: .milliseconds(249))
        await mainActorTurn()
        #expect(pane.files.listCount == 2)
        pane.clock.advance(by: .milliseconds(1))
        try await pane.finishRefresh(3, taking: .seconds(1))
        #expect(pane.clock.sleeperCount == 0)

        try await watch.send(.needsFullListing)
        await pane.clock.waitForSleeper()
        pane.clock.advance(by: .milliseconds(1_999))
        await mainActorTurn()
        #expect(pane.files.listCount == 3)
        pane.clock.advance(by: .milliseconds(1))
        try await pane.finishRefresh(4)
        #expect(pane.clock.sleeperCount == 0)
        #expect(pane.files.listCount == 4)
    }

    @Test("A change during a read waits for the end of the read")
    func changeDuringRead() async throws {
        let pane = try await TestPane(at: "a")
        await pane.files.waitUntilAsked(forBatch: 1)
        let watch = try await pane.system.watch(1)
        try await watch.send(.changed)
        try await watch.send(.changed)
        #expect(pane.files.listCount == 1)
        pane.finish(1)
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)

        try await watch.send(.changed)
        #expect(pane.files.listCount == 2)
        pane.finish(2)
        await pane.clock.waitForSleeper()
        #expect(pane.files.listCount == 2)
        pane.clock.advance(by: .milliseconds(250))
        try await pane.finishRefresh(3)
        #expect(pane.files.listCount == 3)
    }

    @Test("A tab that comes back in the middle of a read refreshes after it", arguments: [1, 2])
    func returnDuringRead(list: Int) async throws {
        // An empty folder has no batch that would tell of the read.
        let pane = try await TestPane(at: "empty")
        await pane.files.waitUntilAsked(forBatch: 1)
        if list == 2 {
            pane.finish(1)
            try await pane.shows(.emptyFolder)
            pane.tab.listing.refresh()
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        }
        pane.folder.pane.addTab(TestPane.tab(try location("c")))
        await pane.files.waitUntilAsked(forBatch: 1, ofList: list + 1)
        pane.folder.pane.selectTab(at: 0)
        try await observed(
            { [folder = pane.folder] in folder.watchedFolder }, where: { $0?.components == [name("empty")] })
        #expect(pane.files.listCount == list + 1)

        pane.finish(list)
        try await pane.shows(.emptyFolder)
        // No pause follows a first listing.
        if list == 2 {
            await pane.clock.waitForSleeper()
            pane.clock.advance(by: .milliseconds(250))
        }
        await pane.files.waitUntilAsked(forBatch: 1, ofList: list + 2)
        #expect(pane.files.listCount == list + 2)
    }

    @Test("While the app is inactive a polling watcher is stopped and any other is kept", arguments: [true, false])
    func inactiveApp(polls: Bool) async throws {
        let pane = try await TestPane(at: "a") { $0.polls = polls }
        try await pane.load()
        pane.folder.isAppActive = false
        #expect(try await pane.system.watch(1).hasEnded == polls)
        #expect((pane.folder.watchedFolder == nil) == polls)

        pane.folder.isAppActive = true
        // A watcher that went on has missed nothing.
        if polls { try await pane.finishRefresh(2) }
        await mainActorTurn()
        #expect(pane.files.listCount == (polls ? 2 : 1))
        #expect(pane.folder.watchedFolder == (try path("a")))
        #expect(pane.system.asked.values.count == (polls ? 2 : 1))
    }

    @Test("A polling watcher does not start while the app is inactive")
    func inactiveAppShowsFolder() async throws {
        let pane = try await TestPane(at: "a") { $0.polls = true }
        try await pane.load()
        pane.folder.isAppActive = false
        try pane.navigate("c")
        let watch = try await pane.system.watch(2)
        try await waitUntil { watch.hasEnded }
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        #expect(pane.folder.watchedFolder == nil)
    }

    @Test("A window that becomes key refreshes a local folder that was listed more than 5 s ago")
    func keyWindow() async throws {
        let pane = try await TestPane(at: "a")
        pane.clock.advance(by: .seconds(10))
        await pane.files.waitUntilAsked(forBatch: 1)
        pane.folder.windowBecameKey()
        try await pane.load()
        pane.clock.advance(by: .seconds(5))
        pane.folder.windowBecameKey()
        #expect(pane.files.listCount == 1)
        pane.clock.advance(by: .milliseconds(1))
        pane.folder.windowBecameKey()
        #expect(pane.files.listCount == 2)

        let remote = try await TestPane(at: "a", in: .connection(ConnectionID()))
        try await remote.load()
        remote.clock.advance(by: .seconds(60))
        remote.folder.windowBecameKey()
        #expect(remote.files.listCount == 1)
        #expect(remote.system.asked.values.isEmpty, "Only a local folder is watched")
    }

    @Test(
        "A pane that becomes active after 30 s refreshes",
        arguments: [FileSystemID.local, .connection(ConnectionID())])
    func inactivePane(_ id: FileSystemID) async throws {
        let pane = try await TestPane(at: "a", in: id)
        try await pane.load()
        pane.window.switchPane()
        await mainActorTurn()
        pane.clock.advance(by: .milliseconds(29_999))
        pane.window.switchPane()
        await mainActorTurn()
        #expect(pane.files.listCount == 1)

        pane.window.switchPane()
        await mainActorTurn()
        pane.clock.advance(by: .seconds(30))
        pane.window.switchPane()
        await mainActorTurn()
        #expect(pane.files.listCount == 2)
    }

    // MARK: - A folder that is gone

    @Test("A folder that was moved is followed without a note")
    func movedFolder() async throws {
        let c = try path("c")
        let pane = try await TestPane(at: "a") { $0.whereabouts = .moved(to: c) }
        try await pane.load()
        try await pane.system.watch(1).sendRootChanged()
        try await pane.arrives(at: c)
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        #expect(pane.folder.summary.note == nil)
        #expect(pane.folder.watchedFolder == c)
    }

    @Test(
        "A folder that is still at its path is shown again without a note",
        arguments: [FolderBookmark.Whereabouts.unchanged, .gone])
    func folderStillThere(_ whereabouts: FolderBookmark.Whereabouts) async throws {
        let pane = try await TestPane(at: "a", "b") { $0.whereabouts = whereabouts }
        try await pane.load()
        try await pane.system.watch(1).sendRootChanged()
        try await pane.finishRefresh(2)
        #expect(pane.tab.location == (try location("a", "b")))
        #expect(pane.tab.history == NavigationHistory())
        #expect(pane.folder.summary.note == nil)
        #expect(pane.folder.watchedFolder == (try path("a", "b")))
        #expect(pane.system.watches.values.count == 2)
    }

    @Test(
        "A folder that is gone leads to the nearest folder above it, with a note until the next navigation",
        arguments: [FolderBookmark.Whereabouts.unchanged, .gone], [1, 2])
    func missingFolder(_ whereabouts: FolderBookmark.Whereabouts, levels: Int) async throws {
        let pane = try await TestPane(at: "a", "b") { $0.whereabouts = whereabouts }
        try await pane.load()
        try await pane.files.base.removeTree(try path("a", "b"))
        if levels == 2 {
            // A file does not count as a folder.
            try await pane.files.base.removeTree(try path("a"))
            try await pane.files.base.writeFile(try path("a"), Data())
        }
        try await pane.system.watch(1).sendRootChanged()
        try await pane.arrives(at: levels == 1 ? try path("a") : .root)
        let note = PaneNote.folderGone(name: "b")
        try await pane.summary { $0.note == note }
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        pane.finish(2)
        #expect(try await pane.shows(.content).note == note)

        // Another tab does not have it, and it is there again with its own.
        pane.folder.pane.addTab(TestPane.tab(try location("c")))
        try await pane.summary { $0.note == nil }
        pane.folder.pane.selectTab(at: 0)
        try await pane.summary { $0.note == note }
        try pane.navigate("c")
        try await pane.summary { $0.note == nil }
    }

    @Test("When a volume vanishes the watcher is stopped, then the pane goes home with a note")
    func vanishedVolume() async throws {
        let a = try path("a")
        let pane = try await TestPane(at: "a", "b")
        try await pane.load()
        let volumes = [VFSPath.root: "Macintosh HD", a: "Disk", try path("c"): "Other"]
        pane.system.volumes.continuation.yield(volumes)
        try await observed({ [folder = pane.folder] in folder.volumeNames }, where: { $0 == volumes })

        var others = volumes
        others[try path("c")] = nil
        pane.system.volumes.continuation.yield(others)
        try await observed({ [folder = pane.folder] in folder.volumeNames }, where: { [others] in $0 == others })
        #expect(pane.tab.location.path == (try path("a", "b")))

        // A list without the root volume moves nobody.
        others[.root] = nil
        pane.system.volumes.continuation.yield(others)
        try await observed({ [folder = pane.folder] in folder.volumeNames }, where: { [others] in $0 == others })
        #expect(pane.tab.location.path == (try path("a", "b")))

        let watch = try await pane.system.watch(1)
        let endedFirst = Recorder<Bool>()
        withObservationTracking {
            _ = pane.tab.location
        } onChange: {
            endedFirst.append(watch.hasEnded)
        }
        pane.system.volumes.continuation.yield([.root: "Macintosh HD"])
        try await pane.arrives(at: try path("home"))
        #expect(endedFirst.values == [true])
        try await pane.summary { $0.note == .volumeGone(name: "Disk") }
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
    }

    // MARK: - The summary

    @Test("Every state that a local folder can have")
    func states() async throws {
        let pane = try await TestPane(at: "a")
        #expect(pane.folder.summary == PaneSummary())
        await pane.files.waitUntilAsked(forBatch: 1)
        pane.files.release()
        #expect(try await pane.shows(.loadingMore(count: 4)).itemCount == 3)
        pane.files.release()
        #expect(try await pane.shows(.content).itemCount == 3)
        pane.tab.listing.refresh()
        try await pane.finishRefresh(2)
        pane.tab.filter = "no such name"
        #expect(try await pane.shows(.noResults).itemCount == 0)
        pane.tab.filter = ""
        try await pane.shows(.content)

        try pane.navigate("empty")
        pane.finish(3)
        try await pane.shows(.emptyFolder)

        try pane.navigate("gone")
        pane.finish(4)
        try await pane.shows(.error(.notFound(try path("gone"))))
    }

    @Test("A privacy denial never shows as an error first")
    func privacyDenial() async throws {
        let a = try path("a")
        let gate = Gate()
        let pane = try await TestPane(at: "a") {
            $0.isPrivacyDenial = true
            $0.privacyGate = gate
        }
        let history = SummaryHistory(pane.folder)
        await pane.files.base.deny(a)
        let changes = pane.tab.listing.changes
        await pane.files.waitUntilAsked(forBatch: 1)
        pane.finish(1)
        try await shownNames(changes) { $0.state == .error(.permissionDenied(a)) }
        await mainActorTurn()
        #expect(pane.folder.summary.state == .loading)

        gate.open()
        try await pane.shows(.accessNeeded)
        // Also not when the tab is shown again.
        pane.folder.pane.addTab(TestPane.tab(try location("c")))
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        pane.folder.pane.selectTab(at: 0)
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 3)
        #expect(history.all.allSatisfy { [.loading, .accessNeeded].contains($0.state) })

        let ordinary = try await TestPane(at: "a")
        await ordinary.files.base.deny(a)
        ordinary.finish(1)
        try await ordinary.shows(.error(.permissionDenied(a)))
    }

    @Test("Free space is read after a listing, for the same folder at most every 10 s, and an error gives nil")
    func freeSpace() async throws {
        let asked = Recorder<VFSPath>()
        let pane = try await TestPane(
            at: "a",
            fileSystem: { files in
                FakeFileSystem(
                    files: files,
                    space: { path in
                        asked.append(path)
                        guard asked.values.count < 3 else { throw VFSError.notFound(path) }
                        return UInt64(asked.values.count * 100)
                    })
            })
        await pane.files.waitUntilAsked(forBatch: 1)
        #expect(asked.values.isEmpty)
        try await pane.load()
        try await pane.summary { $0.freeSpace == 100 }

        let watch = try await pane.system.watch(1)
        pane.clock.advance(by: .milliseconds(9_500))
        try await watch.send(.changed)
        try await pane.finishRefresh(2)
        await mainActorTurn()
        #expect(asked.values.count == 1)
        pane.clock.advance(by: .milliseconds(500))
        try await watch.send(.changed)
        try await pane.finishRefresh(3)
        try await pane.summary { $0.freeSpace == 200 }

        // Another folder is asked for at once, and the first one keeps what is known.
        try pane.navigate("c")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 4)
        #expect(pane.folder.summary.freeSpace == nil)
        pane.finish(4)
        try await waitUntil { asked.values.count == 3 }
        try pane.navigate("a")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 5)
        #expect(pane.folder.summary.freeSpace == 200)
        pane.finish(5)
        try await pane.shows(.content)
        await mainActorTurn()
        let (a, c) = (try path("a"), try path("c"))
        #expect(asked.values == [a, a, c])
        try pane.navigate("c")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 6)
        #expect(pane.folder.summary.freeSpace == nil)
    }

    @Test("The selection is counted, and an empty one or another folder clears the numbers at once")
    func selection() async throws {
        let pane = try await TestPane(at: "a")
        try await pane.load()
        pane.tab.selection = Selection(names: [name("x"), name("y"), name("b"), name("gone")])
        #expect(try await pane.summary { $0.selectedCount > 0 }.selectedCount == 3)
        #expect(pane.folder.summary.selectedSize == 3)
        pane.tab.selection = Selection()
        await mainActorTurn()
        #expect(pane.folder.summary.selectedCount == 0)
        #expect(pane.folder.summary.selectedSize == nil)

        // It is measured again when the folder changes.
        pane.tab.selection.select(name("x"))
        try await pane.summary { $0.selectedSize == 1 }
        try await pane.files.base.remove(try path("a", "x"))
        try await pane.system.watch(1).send(.changed)
        try await pane.finishRefresh(2)
        try await pane.summary { $0.selectedCount == 0 }

        pane.tab.selection.select(name("y"))
        try await pane.summary { $0.selectedSize == 2 }
        try pane.navigate("c")
        await mainActorTurn()
        #expect(pane.folder.summary.selectedCount == 0)
        #expect(pane.folder.summary.selectedSize == nil)
    }

    private static let many = (0..<100_000).map { index in
        Entry(name: name("file \(index)"), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
    }

    @Test("Measuring 100,000 selected items does not hold up the main actor")
    func largeSelection() async throws {
        let pane = try await TestPane(at: "a", batches: [Self.many])
        try await pane.load()
        let names = Set(Self.many.map(\.name))
        let clock = ContinuousClock()
        let rows = pane.tab.listing.rows
        var direct: [Duration] = []
        var gaps: [Duration] = []
        // Other work on the Mac only adds time, so the best round tells what the code itself needs.
        for _ in 1...5 {
            direct.append(clock.measure { #expect(rows.measure(names).count == names.count) })

            pane.tab.selection = Selection(names: names)
            var longest = Duration.zero
            var last = clock.now
            // Not a wait: the turns of the main actor are what is measured.
            while pane.folder.summary.selectedCount != names.count {
                await Task.yield()
                let now = clock.now
                longest = max(longest, now - last)
                last = now
            }
            gaps.append(longest)
            #expect(pane.folder.summary.selectedSize == UInt64(names.count))
            pane.tab.selection = Selection()
            try await pane.summary { $0.selectedCount == 0 }
        }
        print("100,000 selected items: measured directly in \(direct), longest gaps on the main actor \(gaps)")
        #expect(try #require(gaps.min()) < #require(direct.min()) / 4)
    }

    @Test("The numbers of a folder that was left do not arrive")
    func lateMeasurement() async throws {
        let pane = try await TestPane(at: "a", batches: [Self.many])
        pane.tab.selection = Selection(names: Set(Self.many.map(\.name)))
        await pane.files.waitUntilAsked(forBatch: 1)
        pane.files.release()
        // The measurement starts in the same step as this state.
        try await pane.shows(.loadingMore(count: Self.many.count))
        #expect(pane.folder.summary.selectedCount == 0)
        let history = SummaryHistory(pane.folder)
        try pane.navigate("c")
        await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        pane.finish(2)
        try await pane.shows(.content)
        // Only one measurement runs at a time, so this one comes after that of the first folder.
        pane.tab.selection.select(Self.many[0].name)
        try await pane.summary { $0.selectedCount == 1 }
        #expect(history.all.allSatisfy { $0.selectedCount <= 1 })
    }

    @Test("Nothing holds the object, and its watcher ends with it")
    func released() async throws {
        let base = InMemoryFileSystem()
        try await base.createDirectory(try path("a"))
        let files = ListingFileSystem(base)
        let system = FakeSystem()
        let model = PaneModel(tab: TestPane.tab(try location("a")))
        let window = WindowModel(first: model, second: PaneModel(tab: TestPane.tab(try location("a"))))
        var folder: PaneFolder? = PaneFolder(
            window: window, side: .first, services: system.services(files, home: .root), clock: ManualClock())
        await files.waitUntilAsked(forBatch: 1)
        files.release(ofList: 1)
        let watch = try await system.watch(1)
        try await watch.send(.changed)
        #expect(folder?.watchedFolder != nil)

        weak let released = folder
        folder = nil
        #expect(released == nil)
        try await waitUntil { watch.hasEnded }
        // The model goes on without it.
        model.currentTab.navigate(to: try location())
        await mainActorTurn()
        #expect(system.asked.values.count == 1)
    }

    // MARK: - Go to Folder

    @Test(
        "A typed folder starts at the root, the home folder or the folder of the tab",
        arguments: [
            ("/c", ["c"]), ("/", []), ("b", ["a", "b"]), ("./b/../d", ["a", "d"]), ("..", []),
            ("../../../c", ["c"]), ("/../../c", ["c"]), ("~", ["home"]), ("~/e", ["home", "e"]),
            ("~/../c", ["c"]), ("  b  ", ["a", "b"]),
        ])
    func typedPath(_ text: String, _ expected: [String]) async throws {
        let pane = try await TestPane(at: "a")
        #expect(try await pane.folder.path(typed: text) == VFSPath(components: expected.map(name)))
        #expect(pane.tab.location == (try location("a")), "Only the answer is asked for")
    }

    @Test("An empty text, and a home folder on another file system, are refused")
    func refusedText() async throws {
        let pane = try await TestPane(at: "a")
        for text in ["", "  "] {
            await #expect(throws: VFSError.nameInvalid(text)) { try await pane.folder.path(typed: text) }
        }
        let remote = try await TestPane(at: "a", in: .connection(ConnectionID()))
        #expect(try await remote.folder.path(typed: "../c") == path("c"))
        for text in ["~", "~/c"] {
            await #expect(throws: VFSError.nameInvalid("~")) { try await remote.folder.path(typed: text) }
        }
        remote.tab.navigate(to: try location("a", in: .connection(ConnectionID())))
        await #expect(throws: VFSError.unsupported(operation: "makeName")) {
            try await remote.folder.path(typed: "/c")
        }
    }

    @Test("The file system makes every typed name")
    func typedNames() async throws {
        let pane = try await TestPane(
            at: "a",
            fileSystem: { files in
                FakeFileSystem(
                    files: files,
                    name: { text in
                        if text == "bad" { throw VFSError.nameInvalid(text) }
                        return AppCoreTests.name(text.uppercased())
                    })
            })
        #expect(try await pane.folder.path(typed: "b/é") == path("a", "B", "É"))
        #expect(try await pane.folder.path(typed: "~/b") == path("home", "B"))
        await #expect(throws: VFSError.nameInvalid("bad")) { try await pane.folder.path(typed: "/b/bad") }
    }

    @Test("The text of the folder that is shown leads to that folder, whatever its bytes are")
    func unchangedText() async throws {
        let pane = try await TestPane(at: "a")
        for raw in [Data([0x66, 0xFF]), Data("space ".utf8)] {
            let shown = try path("a").appending(FileName(raw: raw))
            pane.tab.navigate(to: Location(fileSystem: .local, path: shown))
            #expect(try await pane.folder.path(typed: shown.typed) == shown)
        }
    }

    @Test("A name of 256 bytes is refused on the local disk")
    func longName() async throws {
        let local = LocalFS()
        let pane = try await TestPane(at: "a", fileSystem: { _ in local })
        let longest = String(repeating: "n", count: 255)
        #expect(try await pane.folder.path(typed: "/" + longest) == path(longest))
        await #expect(throws: VFSError.nameInvalid(longest + "n")) {
            try await pane.folder.path(typed: "/" + longest + "n")
        }
    }
}
