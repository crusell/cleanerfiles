import ConnectionStore
import EngineClient
import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The windows as the app builds them, with a library in a temporary folder and the engine of `CoordinatorFixture`, whose
/// answers the test writes. Every connection has the folders /srv with "www" and "readme", and /srv/www.
@MainActor
final class RemotePaneFixture {
    let base = CoordinatorFixture()
    let library: ConnectionLibrary
    /// Of all connections together.
    let server: RecordingFileSystem
    private let files: InMemoryFileSystem
    let pin = Data(repeating: 7, count: 32)
    /// The local folders that were looked for.
    let searched = Recorder<String>()
    private let local = InMemoryFileSystem(id: .local)
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-pane-\(UUID().uuidString)")
    private let suite = "cfm-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private var windows: MainWindows?
    private var router: EngineEventRouter?
    /// Mounts SMB shares, when the test wants them. The volumes are those that the test sets.
    var shares: (any ShareMounter)?
    let volumes = VolumeFeed()
    /// The volumes that were ejected, which then go.
    let ejected = Recorder<VFSPath>()
    var home: VFSPath { try! path("home") }

    var engine: JobEngineDouble { base.engine }
    var connects: Int { engine.requests.count { if case .connect = $0 { true } else { false } } }
    var disconnects: Int { engine.requests.count { if case .disconnect = $0 { true } else { false } } }
    var lists: Int { server.calls(.list).count }

    init() async throws {
        library = try ConnectionLibrary(directory: folder)
        defaults = try #require(UserDefaults(suiteName: suite))
        let files = InMemoryFileSystem(id: .connection(ConnectionID()))
        for folder in [["srv"], ["srv", "www"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        try await files.writeFile(path("srv", "readme"), Data("x".utf8))
        self.files = files
        server = RecordingFileSystem(files)
        for folder in ["home", "site"] { try await local.createDirectory(path(folder)) }
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    /// Saved with the pin, and as it is stored then. The initial folder is /srv.
    func save(_ spec: ConnectionSpec = sftp()) async throws -> ConnectionSpec {
        var spec = spec
        if spec.initialPath == nil { spec.initialPath = "/srv" }
        try await library.save(spec)
        try await library.setCertificatePin(pin, for: spec.id)
        return try #require(await library.contents.connections.first { $0.id == spec.id })
    }

    /// A folder in /Volumes, which the fake finder finds when it is there.
    func makeLocalFolder(_ path: VFSPath) async throws {
        for count in 1...path.components.count {
            let folder = try VFSPath(components: Array(path.components.prefix(count)))
            if (try? await local.stat(folder, followSymlinks: false)) == nil { try await local.createDirectory(folder) }
        }
    }

    func services() throws -> FolderServices {
        var services = testServices(
            local, home: try path("home"), volumes: volumes.stream, library: { [library] _ in library },
            eject: { [ejected, volumes] in
                ejected.append($0)
                volumes.set([:])
            })
        services.findFolder = { [searched, local] path, _ in
            searched.append(path.typed)
            if path.typed.hasPrefix("/Volumes/") {
                return (try? await local.stat(path, followSymlinks: false)) == nil
                    ? nil : FoundFolder(path: path, bookmark: nil)
            }
            return path.typed == "/site" ? FoundFolder(path: path, bookmark: nil) : nil
        }
        services.shares = shares
        return services.reaching { [files, server] in
            RecordingFileSystem(files, id: .connection($0), sharingCallsOf: server)
        }
    }

    /// The app starts with this window of its last run, or with a new one on /home. The window is open.
    func launch(_ last: WindowModel? = nil) throws -> MainWindow {
        if let last {
            let store = WindowStore(defaults)
            store.opened(last)
            store.appWillQuit()
        }
        let windows = MainWindows(
            arguments: [], services: try services(), defaults: defaults,
            transfers: TransferQueueModel(engine: JobEngineDouble().engine), prompts: base.queue,
            coordinator: base.coordinator
        ) { _ in }
        self.windows = windows
        router = EngineEventRouter(connections: base.connections) { windows.openListings }
        return open(windows.nextWindow())
    }

    func open(_ id: WindowID = WindowID()) -> MainWindow {
        let window = windows!.window(id)
        window.didOpen()
        window.didBecomeKey()
        return window
    }

    func receive(_ update: EngineUpdate) { router?.receive(update) }

    func report(_ spec: ConnectionSpec, _ states: ConnectionState...) {
        for state in states {
            receive(.event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: state))))
        }
    }

    /// The engine has this `connect`, connects and answers it.
    func finish(_ spec: ConnectionSpec, pin: Data?) async throws {
        let call = try await engine.next(.connect(spec, certificatePin: pin))
        report(spec, .connecting, .connected)
        call.reply(.done)
    }

    /// Opens the connection, which is then connected and read.
    func show(_ spec: ConnectionSpec, in window: MainWindow) async throws {
        let opening = Task { await window.open(spec, isSaved: true) }
        try await finish(spec, pin: pin)
        await opening.value
        try await isRead(window.folder(window.model.activePane))
    }

    /// The first folder shows, and the last question about it, that for the free space, has been asked.
    func isRead(_ folder: PaneFolder) async throws {
        try await shows(.content, folder)
        try await until { !server.calls(.freeSpace).isEmpty }
    }

    func shows(_ state: PaneState, _ folder: PaneFolder) async throws {
        try await observed({ folder.summary.state }, where: { $0 == state })
    }

    func isShown(_ name: String, in folder: PaneFolder) -> Bool { folder.tab.listing.rows.names.contains(name) }
}

func folder(_ spec: ConnectionSpec, _ components: String...) throws -> Location {
    Location(fileSystem: .connection(spec.id), path: try VFSPath(components: components.map(name)))
}

@MainActor
private func window(_ first: [Location], _ second: Location) -> WindowModel {
    let window = WindowModel(
        first: PaneModel(tab: TabModel(location: first[0])), second: PaneModel(tab: TabModel(location: second)),
        recentFolders: RecentFolders())
    for location in first.dropFirst() { window.panes.first.addTab(TabModel(location: location)) }
    return window
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PaneStateRemote {
    // MARK: - Restored tabs

    @Test(
        "A restored tab that has never been shown sends nothing, also after another tab has connected its server",
        arguments: [ViewMode.list, .columns])
    func neverShown(_ mode: ViewMode) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let last = window([try folder(spec, "srv", "www"), try location("home")], try location("home"))
        last.panes.first.tabs[0].viewMode = mode
        let main = try app.launch(last)
        let hidden = main.model.panes.first.tabs[0]
        try await app.shows(.emptyFolder, main.folders.first)
        try await app.engine.settle()
        #expect(app.engine.requests.isEmpty && app.server.calls.isEmpty)
        #expect(main.remote?.state(of: spec.id) == nil)

        main.model.activePane = .second
        try await app.show(spec, in: main)
        try await app.engine.settle()
        #expect(app.lists == 1 && app.connects == 1)
        #expect(hidden.listings.allSatisfy { $0.state == .idle } && hidden.isUnchecked)
        #expect(!app.server.calls.contains { $0.paths == [hidden.location.path] })

        main.model.panes.first.selectTab(at: 0)
        try await app.shows(.emptyFolder, main.folders.first)
        try await until { hidden.listings.allSatisfy { $0.state == .loaded } }
        #expect(app.connects == 1)
        // The folder alone, or the columns from the root on.
        #expect(app.lists == (mode == .list ? 2 : 4))
    }

    @Test("A restored tab that shows connects once, in the background: no window asks, and only the banner says so")
    func shown() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch(window([try folder(spec, "srv"), try location("home")], try location("home")))
        let other = app.open()
        #expect(app.connects == 0 && main.folders.first.summary.state != .connecting)
        main.model.panes.first.selectTab(at: 0)

        let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        try await app.shows(.connecting, main.folders.first)
        let reply = app.base.ask(.password, spec)
        try await until { app.base.coordinator.needsAttention(spec.id) }
        for window in [main, other] { #expect(app.base.queue.prompt(in: window.model.id) == nil) }

        for tab in [1, 0] {
            main.model.panes.first.selectTab(at: tab)
            try await app.engine.settle()
        }
        main.model.activePane = .second
        main.model.layout = .single
        try await app.engine.settle()
        main.model.layout = .stacked
        try await app.engine.settle()
        #expect(app.connects == 1 && app.server.calls.isEmpty)

        reply.cancel()
        _ = await reply.value
        app.report(spec, .connected)
        call.reply(.done)
        try await app.shows(.content, main.folders.first)
        #expect(app.lists == 1)
    }

    @Test("Without Reconnect automatically, or when it is no longer saved, a restored tab stays Not connected")
    func notConnected() async throws {
        let app = try await RemotePaneFixture()
        var spec = sftp()
        spec.reconnectAutomatically = false
        spec = try await app.save(spec)
        let gone = sftp()
        let main = try app.launch(window([try folder(spec, "srv")], try folder(gone, "srv")))
        try await until { main.remote?.saved.isEmpty == false }
        for folder in [main.folders.first, main.folders.second] { try await app.shows(.notConnected, folder) }
        main.model.layout = .single
        try await app.engine.settle()
        main.model.layout = .sideBySide
        try await app.engine.settle()
        #expect(app.engine.requests.isEmpty && app.server.calls.isEmpty)
        #expect(main.folders.first.canConnect && main.folders.first.serverName == spec.name)
        #expect(!main.folders.second.canConnect && main.folders.second.serverName == nil)
        #expect(main.folders.second.connection == gone.id && main.folders.second.connectionState == nil)

        main.model.perform(.reconnect)
        try await app.finish(spec, pin: app.pin)
        try await app.shows(.content, main.folders.first)
    }

    // MARK: - Opening

    @Test("The pane is Connecting from the turn on in which it gets there, and is read once when connected")
    func opening() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let pane = main.folders.first
        try await app.shows(.emptyFolder, pane)
        let seen = Recorder<String>()
        let watching = Task {
            for await value in Observations({ (pane.connection != nil, pane.connectionState, pane.summary.state) }) {
                seen.append(
                    value.0 ? "\(String(describing: value.1?.paneState)) \(value.2)" : "local \(value.2)")
            }
        }
        defer { watching.cancel() }
        let opening = Task { await main.open(spec, isSaved: true) }
        let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        #expect(pane.tab.location == (try folder(spec, "srv")) && pane.connectionState == .connecting)
        try await app.shows(.connecting, pane)
        try await app.engine.settle()
        #expect(app.server.calls.isEmpty)
        #expect(
            seen.values.allSatisfy { $0.hasPrefix("local") || $0.hasPrefix("Optional(AppCore.PaneState.connecting)") })
        #expect(!seen.values.contains { $0.hasSuffix("notConnected") })

        app.report(spec, .connecting, .connected)
        call.reply(.done)
        await opening.value
        try await app.shows(.content, pane)
        try await observed({ pane.tab.capabilities }, where: { $0 != nil })
        try await app.engine.settle()
        #expect(app.lists == 1 && app.connects == 1 && app.server.calls(.capabilities).count == 1)

        await main.open(spec, isSaved: true, in: .newTab)
        try await app.shows(.content, pane)
        #expect(pane.pane.tabs.count == 2 && app.connects == 1, "It is connected already")
    }

    @Test("A connect that fails at once shows why, and the pane does not try again")
    func failsAtOnce() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let connects = Recorder<Request>()
        app.base.coordinator.send = { request in
            connects.append(request)
            throw VFSError.unsupported(operation: "connect")
        }
        await main.open(spec, isSaved: true)
        try await app.shows(.error(.unsupported(operation: "connect")), main.folders.first)
        try await app.engine.settle()
        #expect(connects.values.count == 1 && main.folders.first.connection == spec.id)
        #expect(app.server.calls.isEmpty)
    }

    @Test("An initial folder that no path can hold connects nothing and goes nowhere")
    func invalidFolder() async throws {
        let app = try await RemotePaneFixture()
        var spec = sftp()
        spec.initialPath = "/srv/../etc"
        let main = try app.launch()
        await main.open(spec, isSaved: false)
        try await app.engine.settle()
        #expect(app.engine.requests.isEmpty)
        #expect(main.folders.first.tab.location == (try location("home")))
    }

    enum OtherPane: CaseIterable { case stays, changes, connectFails, isTarget }

    @Test(
        "The Local Folder opens in the other pane once connected, if that one is as it was",
        arguments: OtherPane.allCases)
    func localFolder(_ other: OtherPane) async throws {
        let app = try await RemotePaneFixture()
        var spec = sftp()
        spec.localFolder = "/site"
        spec = try await app.save(spec)
        let main = try app.launch()
        let opening = Task { await main.open(spec, isSaved: true, in: other == .isTarget ? .otherPane : .activePane) }
        let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        // The panes look for their own folder, for its bookmark.
        #expect(!app.searched.values.contains("/site"))
        let second = main.model.panes.second.currentTab
        if other == .changes { second.navigate(to: try location()) }
        if other == .connectFails {
            call.fail(.timedOut)
        } else {
            app.report(spec, .connecting, .connected)
            call.reply(.done)
        }
        await opening.value
        let expected: Location =
            switch other {
            case .stays: try location("site")
            case .changes: try location()
            case .connectFails: try location("home")
            case .isTarget: try folder(spec, "srv")
            }
        #expect(second.location == expected)
        #expect(main.folders.first.connection == (other == .isTarget ? nil : spec.id))
        if other == .connectFails { try await app.shows(.offline, main.folders.first) }
    }

    @Test("Opening a server whose question waits in the background brings the question to the window")
    func waitingQuestion() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch(window([try folder(spec, "srv")], try location("home")))
        _ = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        let reply = app.base.ask(.password, spec)
        try await until { app.base.coordinator.needsAttention(spec.id) }
        let opening = Task { await main.open(spec, isSaved: true) }
        _ = try await app.base.waitForQuestion(in: main.model.id)
        try app.base.type("typed", remember: false, in: main.model.id)
        #expect(await reply.value == .secret("typed"))
        opening.cancel()
    }

    // MARK: - The end of a connection

    @Test(
        "After the engine has gone Reconnect connects, and every folder is read again without a question",
        arguments: [ViewMode.list, .columns])
    func engineGone(_ mode: ViewMode) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        main.folders.first.tab.viewMode = mode
        try await app.show(spec, in: main)
        let listings = main.folders.first.tab.listings
        try await until { listings.allSatisfy { $0.state == .loaded } }
        let before = app.lists
        #expect(before == listings.count)

        app.receive(.status(.interrupted))
        try await app.shows(.reconnecting(attempt: nil), main.folders.first)
        try await app.engine.settle()
        #expect(app.lists == before && app.connects == 1)
        #expect(app.isShown("readme", in: main.folders.first), "The rows stay")

        main.model.perform(.reconnect)
        try await app.finish(spec, pin: app.pin)
        try await app.shows(.content, main.folders.first)
        try await until { listings.allSatisfy { $0.state == .loaded } }
        try await app.engine.settle()
        #expect(app.lists == before * 2 && app.connects == 2)
        #expect(app.base.queue.prompt(in: main.model.id) == nil && !app.base.coordinator.needsAttention)
    }

    @Test("The pane follows the connection while nobody reads the folder")
    func follows() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        app.report(spec, .reconnecting(attempt: 1))
        try await app.shows(.reconnecting(attempt: 1), main.folders.first)
        app.report(spec, .reconnecting(attempt: 2))
        try await app.shows(.reconnecting(attempt: 2), main.folders.first)
        app.report(spec, .disconnected(.failed(.timedOut)))
        try await app.shows(.offline, main.folders.first)
        app.receive(.status(.waiting))
        try await app.shows(.waitingForService, main.folders.first)
        #expect(main.folders.second.summary.state == .emptyFolder, "A folder on the Mac waits for nobody")
        #expect(app.lists == 1)
    }

    @Test("Another folder of a server that is not connected connects it, and the question comes to the window")
    func navigation() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        app.report(spec, .disconnected(.idle))
        try await app.shows(.disconnected, main.folders.first)
        try await app.engine.settle()
        #expect(app.connects == 1)

        main.folders.first.tab.navigate(to: try folder(spec, "srv", "www"))
        _ = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        let reply = app.base.ask(.password, spec)
        _ = try await app.base.waitForQuestion(in: main.model.id)
        try app.base.type("typed", remember: false, in: main.model.id)
        #expect(await reply.value == .secret("typed"))
        #expect(app.lists == 1)
        app.report(spec, .connected)
        try await app.shows(.emptyFolder, main.folders.first)
        #expect(app.lists == 2 && app.connects == 2)
    }

    @Test("A typed path asks nothing of a server that is not connected")
    func typedPath() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        #expect(try await main.folders.first.path(typed: "www") == (try path("srv", "www")))
        app.report(spec, .disconnected(.requested))
        let before = app.server.calls.count
        await #expect(throws: VFSError.connectionLost) { try await main.folders.first.path(typed: "www") }
        main.folders.first.directoriesChanged([try folder(spec, "srv")])
        try await app.engine.settle()
        #expect(app.server.calls.count == before && app.connects == 1)
    }

    @Test(
        "A pane that is active again after 30 s reads a connected server again, and leaves a closed one alone",
        arguments: [true, false])
    func activeAgain(isConnected: Bool) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        try await app.base.connect(spec).reply(.done)
        app.base.report(spec, .connected)
        let clock = ManualClock()
        let model = window([try folder(spec, "srv")], try location("home"))
        let remote = RemoteConnections(
            coordinator: app.base.coordinator, library: Task { [library = app.library] in library })
        let pane = PaneFolder(
            window: model, side: .first, services: try app.services(), remote: remote, clock: clock)
        try await app.isRead(pane)
        #expect(app.lists == 1)
        if !isConnected { app.base.report(spec, .disconnected(.idle)) }

        for (pause, lists) in [(Duration.seconds(29), 1), (.seconds(30), isConnected ? 2 : 1)] {
            let calls = app.server.calls.count
            model.activePane = .second
            try await app.engine.settle()
            clock.advance(by: pause)
            model.activePane = .first
            if lists > app.lists { try await until { app.lists == lists } }
            try await app.engine.settle()
            #expect(app.lists == lists)
            if !isConnected { #expect(app.server.calls.count == calls && app.connects == 1) }
        }
    }
}
