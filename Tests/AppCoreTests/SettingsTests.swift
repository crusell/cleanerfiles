import ConnectionStore
import Credentials
import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The settings (ui.md section 9.9) and, one by one, whoever reads them.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_Settings {
    private let suite = "cfm-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let settings: SettingsModel
    private let double = JobEngineDouble()

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        settings = SettingsModel(defaults)
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// Everything, to compare.
    private func values(_ model: SettingsModel) -> [String] {
        [
            "\(model.newWindows)", "\(model.viewMode)", "\(model.foldersFirst)", "\(model.showsHiddenFiles)",
            "\(model.previewLimit)", "\(model.density)", "\(model.listTextSize)", "\(model.showsParentFolderRow)",
            "\(model.emphasisesActivePane)", "\(model.showsTabBar)", "\(model.springLoadingDelay as Int?)",
            "\(model.whenFileExists)", "\(model.transferSessions)", "\(model.verifiesUploads)",
            "\(model.preservesModified)", "\(model.preservesPermissions)", "\(model.warnsBeforeUnencrypted)",
            "\(model.editor as EditorApp?)", "\(model.engine)", "\(model.confirmsTerminalPaste)",
            "\(model.serversWriteClipboard)",
        ]
    }

    /// Another value for every setting.
    private func changeAll() {
        settings.newWindows = .homeFolders
        settings.viewMode = .icons
        settings.foldersFirst = false
        settings.showsHiddenFiles = true
        settings.previewLimit = 10
        settings.density = .compact
        settings.listTextSize = 15
        settings.showsParentFolderRow = true
        settings.emphasisesActivePane = true
        settings.showsTabBar = true
        settings.springLoadingDelay = nil
        settings.whenFileExists = .skip
        settings.transferSessions = 2
        settings.verifiesUploads = true
        settings.preservesModified = false
        settings.preservesPermissions = true
        settings.warnsBeforeUnencrypted = false
        settings.editor = EditorApp(bundleID: "test.editor", name: "Editor")
        settings.engine.runningItems = 2
        settings.engine.speedLimit = 1_000_000
        settings.engine.resumesInterruptedTransfers = false
        settings.engine.completedTransfers = .removeOnQuit
        settings.engine.cacheSizeLimit = 1 << 30
        settings.engine.quarantinesDownloads = false
        settings.engine.keepAliveSeconds = 60
        settings.engine.reconnectAttempts = 0
        settings.engine.idleDisconnectSeconds = nil
        settings.confirmsTerminalPaste = false
        settings.serversWriteClipboard = true
    }

    // MARK: - The values

    @Test("The defaults are the documented ones")
    func standard() {
        #expect(settings.newWindows == .lastSession && settings.viewMode == .list && settings.foldersFirst)
        #expect(!settings.showsHiddenFiles && settings.previewLimit == 50)
        #expect(settings.density == .regular && settings.listTextSize == 13)
        #expect(!settings.showsParentFolderRow && !settings.emphasisesActivePane && !settings.showsTabBar)
        #expect(settings.springLoadingDelay == 600)
        #expect(settings.whenFileExists == .ask && settings.transferSessions == 4)
        #expect(!settings.verifiesUploads && settings.preservesModified && !settings.preservesPermissions)
        #expect(settings.warnsBeforeUnencrypted && settings.editor == nil)
        #expect(settings.engine == EngineSettings())
        #expect(settings.confirmsTerminalPaste && !settings.serversWriteClipboard)
    }

    @Test("Every setting is stored when it changes and is there in the next run")
    func stored() {
        let before = values(settings)
        changeAll()
        let changed = values(settings)
        #expect(zip(before, changed).allSatisfy(!=))
        #expect(values(SettingsModel(defaults)) == changed)
        #expect(values(SettingsModel()) == before)
    }

    @Test("A stored value that does not fit counts as not set")
    func damaged() {
        let standard = values(settings)
        changeAll()
        let names = defaults.persistentDomain(forName: suite)?.keys.sorted() ?? []
        #expect(names.count == 29)
        for name in names { defaults.set(["no such value"], forKey: name) }
        #expect(values(SettingsModel(defaults)) == standard)
        for name in names { defaults.set(-1, forKey: name) }
        defaults.set("resume", forKey: "transfers.whenFileExists")
        let model = SettingsModel(defaults)
        #expect(model.engine.runningItems == 4 && model.engine.keepAliveSeconds == 30 && model.engine.speedLimit == nil)
        #expect(model.whenFileExists == .ask && model.transferSessions == 4 && model.previewLimit == 50)
    }

    // MARK: - The engine

    @Test("A change of any engine setting sends all of them once, and a change of another sends nothing")
    func engineSettings() async throws {
        let engine = AppEngine(
            jobs: double.engine, updates: AsyncStream { _ in },
            coordinator: PromptCoordinator(
                prompts: PromptQueue(), connections: ConnectionStates(),
                credentials: CredentialStore(keychain: InMemoryKeychain())),
            listings: { [] }, directoriesChanged: { _ in }, settings: settings)
        engine.start()
        try await double.next(.listJobs).reply(.jobs([]))
        let changes: [(inout EngineSettings) -> Void] = [
            { $0.runningItems = 2 }, { $0.speedLimit = 1_000_000 }, { $0.resumesInterruptedTransfers = false },
            { $0.completedTransfers = .removeOnQuit }, { $0.cacheSizeLimit = 1 << 30 },
            { $0.quarantinesDownloads = false }, { $0.keepAliveSeconds = 60 }, { $0.reconnectAttempts = 0 },
            { $0.idleDisconnectSeconds = nil },
        ]
        var expected: [Request] = [.listJobs]
        for change in changes {
            change(&settings.engine)
            try await double.next(.updateSettings(settings.engine)).reply(.done)
            expected.append(.updateSettings(settings.engine))
            try await double.settle()
            #expect(double.requests == expected)
        }

        settings.density = .compact
        settings.engine.runningItems = 2
        try await double.settle()
        #expect(double.requests == expected)

        // While one is on its way, the last of several changes follows it.
        settings.engine.runningItems = 3
        let call = try await double.next(.updateSettings(settings.engine))
        settings.engine.runningItems = 5
        settings.engine.runningItems = 6
        try await double.settle()
        call.fail(.connectionLost)
        try await double.next(.updateSettings(settings.engine)).reply(.done)
        try await double.settle()
        #expect(double.requests.count == expected.count + 2)
    }

    // MARK: - Transfers

    private func commands() throws -> FileCommandsModel {
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left"))),
            second: PaneModel(tab: TabModel(location: try location("right"))), settings: settings,
            transfers: TransferQueueModel(engine: double.engine))
        self.window = window
        return window.fileCommands
    }
    private var window: WindowModel?

    private func spec(_ submit: () throws -> Void) async throws -> JobSpec {
        try submit()
        let call = try await double.nextSubmit()
        defer { call.reply(.jobID(UUID())) }
        guard case .submit(let spec) = call.request else { throw NotMet() }
        return spec
    }

    @Test("What happens when a file exists is for copies and moves that have no answer of their own")
    func whenFileExists() async throws {
        let (commands, item, folder) = (try commands(), try location("left", "a"), try location("right"))
        let sources = [SourceRef(location: item)]
        for policy in SettingsModel.filePolicies {
            settings.whenFileExists = policy
            let copy = try await spec { commands.submit(copyOf([item], to: folder), for: .copy) }
            let move = try await spec { commands.submit(moveOf([item], to: folder), for: .move) }
            #expect(copy.conflictPolicy == policy && move.conflictPolicy == policy)
        }
        settings.whenFileExists = .overwrite
        let duplicate = try await spec {
            commands.submit(.copy(sources: sources, destinationDirectory: folder), .keepBoth, for: .duplicate)
        }
        #expect(duplicate.conflictPolicy == .keepBoth)
        let rename = try await spec {
            commands.submit(
                .renameBatch(directory: folder, renames: [RenamePair(from: name("a"), to: name("b"))]), for: .rename)
        }
        #expect(rename.conflictPolicy == .ask)
    }

    @Test("A drag out of the app never replaces a file without a question")
    func dragOut() async throws {
        settings.whenFileExists = .overwrite
        let (commands, item) = (try commands(), try location("left", "a"))
        let spec = try await spec {
            Task { try? await commands.fulfilPromise(of: item, at: URL(filePath: "/right/a")) }
        }
        #expect(spec.conflictPolicy == .ask)
    }

    @Test("Dates, permissions and the check after an upload are in the job")
    func jobOptions() async throws {
        let server = Location(fileSystem: .connection(ConnectionID()), path: .root)
        let (commands, item, folder) = (try commands(), try location("left", "a"), try location("right"))
        let before = try await spec { commands.submit(copyOf([item], to: server), for: .copy) }
        #expect(before.preserveModified && !before.preservePermissions && before.verification == .size)

        settings.preservesModified = false
        settings.preservesPermissions = true
        settings.verifiesUploads = true
        let upload = try await spec { commands.submit(copyOf([item], to: server), for: .copy) }
        #expect(!upload.preserveModified && upload.preservePermissions && upload.verification == .checksum)
        let local = try await spec { commands.submit(copyOf([item], to: folder), for: .copy) }
        #expect(local.verification == .size)
    }

    @Test("A prepared transfer gets the options, and keeps what its own list says about files that exist")
    func prepared() async throws {
        settings.whenFileExists = .overwrite
        settings.preservesPermissions = true
        let files = InMemoryFileSystem(id: .local)
        for folder in ["left", "right"] { try await files.createDirectory(location(folder).path) }
        try await files.writeFile(location("left", "a").path, Data())
        let model = PreparedTransfersModel(
            transfers: TransferQueueModel(engine: double.engine), store: nil,
            fileSystem: { $0 == .local ? files : nil }, savedConnections: { [] }, settings: settings)
        model.add(.copy, [try location("left", "a")], to: try location("right"))
        let spec = try await spec { Task { await model.go(from: UUID()) } }
        #expect(spec.conflictPolicy == .ask && spec.preservePermissions)
    }

    // MARK: - Connections

    @Test("A new connection gets the default number of transfers at once")
    func transferSessions() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.windows.settings.transferSessions = 2
        fixture.model.add(.sftp)
        #expect(fixture.model.editor?.draft.maxTransferSessions == 2)

        let sheet = QuickConnectModel(settings: fixture.windows.settings, saved: { [] })
        sheet.text = "sftp://example.org"
        #expect(sheet.choice?.connection.maxTransferSessions == 2)

        let hosts = Task { try await ConnectionImportChoice.sshHosts(from: fixture.base.coordinator) }
        try await fixture.engine.next(.listSSHConfigHosts).reply(.sshConfigHosts(["one"]))
        #expect(try await hosts.value.found.map(\.maxTransferSessions) == [2])
    }

    @Test("Without the warning a password goes at once, and with it again the user is asked")
    func unencrypted() async throws {
        let fixture = CoordinatorFixture()
        fixture.coordinator.settings = settings
        var spec = ConnectionSpec(name: "Example", protocol: .ftp, host: "example.org")
        spec.user = "demo"
        settings.warnsBeforeUnencrypted = false
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        #expect(fixture.queue.waiting.isEmpty)

        settings.warnsBeforeUnencrypted = true
        let reply = fixture.ask(.password, spec)
        try await until { !fixture.queue.waiting.isEmpty }
        let prompt = try #require(fixture.queue.prompt(in: fixture.window))
        guard case .request(.unencrypted) = prompt.content else { throw NotMet() }
        fixture.queue.answer(prompt.id, with: .cancel)
        #expect(await reply.value == .cancelled)
    }

    // MARK: - Quick Look and drags

    @Test("The size above which a preview waits for the user is read for each file")
    func previewLimit() {
        let (connections, connection) = (ConnectionStates(), ConnectionID())
        connections.add(connection)
        _ = connections.change(connection, to: .connected)
        let cache = QuickLookCache(
            engine: double.engine, connections: connections, settings: settings, clock: ManualClock())
        func show(_ name: String, _ size: UInt64) -> QuickLookCache.State {
            let location = Location(
                fileSystem: .connection(connection), path: try! VFSPath.root.appending(.init(raw: Data(name.utf8))))
            cache.show(
                QuickLookCache.Item(
                    Entry(
                        name: FileName(raw: Data(name.utf8)), kind: .file, size: size, modified: nil, isHidden: false,
                        backendSpecific: [:]), at: location))
            return cache.state
        }
        #expect(show("a", 50_000_000) == .waiting && show("b", 50_000_001) == .notFetched)
        settings.previewLimit = 2
        #expect(show("c", 2_000_000) == .waiting && show("d", 2_000_001) == .notFetched)
    }

    @Test("The next target of a drag waits for the new delay, or does not open")
    func springLoading() async {
        let (clock, opened) = (ManualClock(), Recorder<String>())
        let spring = SpringLoading(clock: clock, settings: settings)
        settings.springLoadingDelay = 1_000
        spring.hover("a") { opened.append("a") }
        await clock.waitForSleeper()
        #expect(clock.sleeps == [.seconds(1)])
        clock.advance(by: .seconds(1))
        while opened.values.isEmpty, !Task.isCancelled { await Task.yield() }

        settings.springLoadingDelay = nil
        spring.hover("b") { opened.append("b") }
        await mainActorTurns()
        #expect(clock.sleeperCount == 0 && opened.values == ["a"])
    }

    // MARK: - Windows

    private func windows() throws -> MainWindows {
        MainWindows(
            arguments: [], services: testServices(InMemoryFileSystem(id: .local), home: try location("home").path),
            defaults: defaults, settings: settings
        ) { _ in }
    }

    /// Two windows that are stored, as if the app had quit with them.
    private func storeWindows() throws -> [WindowID] {
        let store = WindowStore(defaults)
        let windows = try (0..<2).map { _ in
            WindowModel(
                first: PaneModel(tab: TabModel(location: try location("a"))),
                second: PaneModel(tab: TabModel(location: try location("b"))))
        }
        for window in windows {
            store.opened(window)
            store.becameKey(window.id)
        }
        store.appWillQuit()
        return windows.map(\.id)
    }

    @Test("The app opens the windows of the last session, or one with two home folders and forgets the others")
    func newWindows() throws {
        let stored = try storeWindows()
        #expect(try windows().nextWindow() == stored[0])

        settings.newWindows = .homeFolders
        let windows = try windows()
        let id = windows.nextWindow()
        #expect(!stored.contains(id) && windows.otherWindows().isEmpty)
        #expect(windows.window(id).model.panes.first.currentTab.location == (try location("home")))

        settings.newWindows = .lastSession
        #expect(try !stored.contains(self.windows().nextWindow()))
    }

    @Test("Density, text size, tab bar and hidden files are for new windows, and a change for the open ones too")
    func windowDefaults() async throws {
        settings.density = .compact
        let windows = try windows()
        let (first, second) = (windows.window(UUID()), windows.window(UUID()))
        #expect(first.model.density == .compact && first.model.listTextSize == 13)

        // The View menu is for one window, and another setting leaves that alone.
        second.model.density = .comfortable
        settings.listTextSize = 16
        settings.showsTabBar = true
        settings.showsHiddenFiles = true
        for model in [first.model, second.model] {
            try await until { model.listTextSize == 16 && model.showsTabBar && model.showsHiddenFiles }
        }
        #expect(first.model.density == .compact && second.model.density == .comfortable)
        settings.density = .regular
        try await until { first.model.density == .regular && second.model.density == .regular }

        let third = windows.window(UUID()).model
        #expect(third.listTextSize == 16 && third.showsTabBar && third.showsHiddenFiles)
    }

    @Test("A window of the last session keeps its own density, text size, tab bar and hidden files")
    func storedWindow() throws {
        let id = try storeWindows()[0]
        settings.density = .compact
        settings.showsTabBar = true
        settings.foldersFirst = false
        let model = try windows().window(id).model
        #expect(model.density == .regular && !model.showsTabBar)
        #expect(!model.panes.first.currentTab.foldersFirst, "This one is the same everywhere")
    }

    @Test("Folders first is for every tab, and the view for new tabs")
    func tabs() async throws {
        settings.viewMode = .icons
        let window = try windows().window(UUID()).model
        let first = window.panes.first.currentTab
        #expect(first.viewMode == .icons && first.foldersFirst)
        settings.viewMode = .columns
        window.perform(.newTab)
        let second = window.panes.first.currentTab
        #expect(second !== first && second.viewMode == .columns && first.viewMode == .icons)
        settings.foldersFirst = false
        window.perform(.newTab)
        #expect(!window.panes.first.currentTab.foldersFirst)
    }

    @Test("A new tab in column view shows hidden files in every column")
    func hiddenFilesInColumns() throws {
        settings.viewMode = .columns
        settings.showsHiddenFiles = true
        let window = try windows().window(UUID()).model
        window.perform(.newTab)
        let listings = window.panes.first.currentTab.listings
        #expect(listings.count > 1 && listings.allSatisfy { $0.arrangement.showsHiddenFiles })
    }

    @Test("A change of folders first reaches the tabs that are open")
    func foldersFirst() async throws {
        let windows = try windows()
        let window = windows.window(UUID())
        settings.foldersFirst = false
        try await until { !window.model.panes.first.currentTab.foldersFirst }
        #expect(!window.model.panes.second.currentTab.listing.arrangement.foldersFirst)
    }
}

/// The sheet of Manage Known Hosts….
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_KnownHosts {
    private let fixture = CoordinatorFixture()
    private let hosts = ["a.example.org", "[127.0.0.1]:2201", "c.example.org"].map {
        KnownHost(hostPattern: $0, keyType: "ssh-ed25519", fingerprint: "SHA256:\($0)", trustedAt: nil)
    }
    private var engine: JobEngineDouble { fixture.engine }

    private func loaded() async throws -> KnownHostsModel {
        let model = KnownHostsModel(coordinator: fixture.coordinator)
        #expect(model.rows == nil && engine.requests.isEmpty)
        async let load: Void = model.load()
        try await engine.next(.listKnownHosts).reply(.knownHosts(hosts))
        await load
        return model
    }

    @Test("Opening lists the hosts, and Forget sends one request for each selected row and reads the list again")
    func forget() async throws {
        let model = try await loaded()
        #expect(model.rows?.map(\.host) == hosts && !model.hasFailed)

        model.selection = Set(model.rows?.dropFirst().map(\.id) ?? [])
        async let forgotten: Void = model.forgetSelection()
        try await engine.next(.forgetKnownHost(hosts[1])).reply(.done)
        try await engine.next(.forgetKnownHost(hosts[2])).reply(.done)
        try await engine.next(.listKnownHosts).reply(.knownHosts([hosts[0]]))
        await forgotten
        #expect(model.rows?.map(\.host) == [hosts[0]] && model.selection.isEmpty && !model.hasFailed)
        #expect(
            engine.requests == [
                .listKnownHosts, .forgetKnownHost(hosts[1]), .forgetKnownHost(hosts[2]), .listKnownHosts,
            ])
    }

    @Test("Forget takes the rows that were selected when it was confirmed, whatever is selected meanwhile")
    func selectionChanges() async throws {
        let model = try await loaded()
        let ids = try #require(model.rows).map(\.id)
        model.selection = [ids[0], ids[1]]
        async let forgotten: Void = model.forgetSelection()
        let first = try await engine.next(.forgetKnownHost(hosts[0]))
        model.selection = [ids[2]]
        first.reply(.done)
        try await engine.next(.forgetKnownHost(hosts[1])).reply(.done)
        try await engine.next(.listKnownHosts).reply(.knownHosts([hosts[2]]))
        await forgotten
        #expect(!engine.requests.contains(.forgetKnownHost(hosts[2])) && model.selection == [ids[2]])
    }

    @Test("A host that cannot be forgotten stays in the list and selected, and the sheet says so")
    func failure() async throws {
        let model = try await loaded()
        model.selection = Set(model.rows?.map(\.id) ?? [])
        async let forgotten: Void = model.forgetSelection()
        try await engine.next(.forgetKnownHost(hosts[0])).reply(.done)
        try await engine.next(.forgetKnownHost(hosts[1])).fail(.connectionLost)
        try await engine.next(.listKnownHosts).reply(.knownHosts(Array(hosts.dropFirst())))
        await forgotten
        #expect(model.hasFailed && model.rows?.count == 2 && model.selection.count == 2)

        async let load: Void = model.load()
        try await engine.next(.listKnownHosts).fail(.connectionLost)
        await load
        #expect(model.hasFailed && model.rows?.count == 2)
    }

    @Test("A key that the file has twice is one row")
    func twice() async throws {
        let model = KnownHostsModel(coordinator: fixture.coordinator)
        async let load: Void = model.load()
        try await engine.next(.listKnownHosts).reply(.knownHosts([hosts[0], hosts[0]]))
        await load
        #expect(model.rows?.count == 1)
    }
}
