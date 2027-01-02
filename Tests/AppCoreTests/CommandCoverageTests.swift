import ConnectionStore
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// What a command changes or asks for.
private enum Effect {
    /// The app or macOS gets it, or a view of the window.
    case app, view
    /// What the engine was asked, and the pasteboard.
    case engine, pasteboard
    case location, otherLocation, tabs, otherTabs, currentTab, selection, sort, viewMode, filter, listing, measuring
    case density, layout, split, size, hiddenFiles, parentRow, tabBar, sidebar, inspector, panel, region, activePane
    case connectSheet, listSheet, renameSheet, patternSheet, prepared, syncWindow
}

/// Who has to bring the command.
private enum Owner { case archives }

private enum Row {
    case does(Effect)
    /// A later task of the roadmap. Until then the command is disabled with a reason.
    case later(Owner)
}

/// Every case of `Command` and its observable effect. There is no default, so that a new command needs a row.
private func row(_ command: Command) -> Row {
    switch command {
    case .extractHere, .extractToOtherPane: .later(.archives)
    case .synchroniseFolders, .runSyncPreset: .does(.syncWindow)

    case .settings, .hide, .hideOthers, .quit, .newWindow, .connections, .customiseToolbar, .enterFullScreen, .minimise,
        .zoom, .help, .keyboardShortcuts, .openWith:
        .does(.app)
    case .open, .quickLook, .find, .share, .closeWindow, .goToFolder, .commandPalette, .openContextMenu, .rename,
        .deleteImmediately:
        .does(.view)
    case .newFolder, .newFile, .copyToOtherPane, .moveToOtherPane, .duplicate, .trashOrDelete, .paste,
        .moveItemHere, .undo, .redo, .pauseAllTransfers, .resumeAllTransfers,
        .clearCompletedTransfers, .startPreparedTransfers, .editInExternalEditor, .disconnect, .reconnect,
        .connect:
        .does(.engine)
    case .cut, .copy, .copyPath, .copyURL: .does(.pasteboard)
    case .prepareCopyToOtherPane, .prepareMoveToOtherPane, .openTransferList: .does(.prepared)
    case .batchRename: .does(.renameSheet)
    case .selectByPattern: .does(.patternSheet)
    case .saveTransferList, .manageTransferLists: .does(.listSheet)
    case .connectToServer: .does(.connectSheet)
    case .newTab, .closeTab, .moveTabToNewWindow: .does(.tabs)
    case .moveTabToOtherPane: .does(.otherTabs)
    case .swapPanes: .does(.otherLocation)
    case .showPreviousTab, .showNextTab: .does(.currentTab)
    case .selectAll, .invertSelection, .deselectAll, .moveFocusRowUp, .moveFocusRowDown, .toggleFocusRow,
        .toggleFocusRowAndMoveDown:
        .does(.selection)
    case .filterInPane: .does(.filter)
    case .showHiddenFiles: .does(.hiddenFiles)
    case .showParentFolderRow: .does(.parentRow)
    case .bigger, .smaller: .does(.size)
    case .showSidebar: .does(.sidebar)
    case .showInspector, .getInfo: .does(.inspector)
    case .showTransfers, .showTerminal, .openTerminalHere: .does(.panel)
    case .showTabBar: .does(.tabBar)
    case .equalisePanes: .does(.split)
    case .setViewMode: .does(.viewMode)
    case .sortBy: .does(.sort)
    case .setDensity: .does(.density)
    case .setLayout: .does(.layout)
    case .back, .forward, .enclosingFolder, .home, .desktop, .documents, .downloads, .go: .does(.location)
    case .sameFolderInOtherPane: .does(.otherLocation)
    case .switchPane: .does(.activePane)
    case .focusNextRegion, .focusPreviousRegion: .does(.region)
    case .reload: .does(.listing)
    case .calculateSize: .does(.measuring)
    // It ends a cut.
    case .cancel: .does(.pasteboard)
    }
}

/// Every command: those of the document and of the menus, and one of each kind that has a value of its own.
private let all: [Command] = {
    let menus = MenuBar.Menu.allCases.flatMap { MenuBar.groups(in: $0).joined() }.flatMap { item in
        switch item {
        case .command(let command): [command]
        case .submenu(_, let commands): commands
        }
    }
    var seen: Set<Command> = []
    return
        (CommandRow.commands.sorted { $0.key < $1.key }.flatMap(\.value) + menus + Command.contextCommands
        + Command.ofSystem + [.openTransferList("List")]).filter { seen.insert($0).inserted }
}()

private final class NoScreen: TerminalScreen {
    func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) {}
    func end() {}
    var onPrompt: (@MainActor (Bool) -> Void)?
    func enter(_ line: [UInt8]) -> Bool { false }
}

/// A window on /left, where "a" is selected, and /right, with one tab more in the first pane, as the app builds it.
@MainActor private final class Desk {
    let app: RemotePaneFixture
    let engine = JobEngineDouble()
    let server: ConnectionSpec
    let pasteboard = FakePasteboard()
    let calls = Recorder<String>()
    private let commands = Recorder<String>()
    private let syncWindows = Recorder<SyncSessionID>()
    private let recording: RecordingFileSystem
    private let windows: MainWindows
    private let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-coverage-\(UUID().uuidString)")
    let main: MainWindow
    var window: WindowModel { main.model }
    var tab: TabModel { window.panes.first.currentTab }

    init() async throws {
        app = try await RemotePaneFixture()
        server = try await app.save()
        let files = InMemoryFileSystem(id: .local)
        for name in ["left", "right", "home"] { try await files.createDirectory(path(name)) }
        try await files.createDirectory(path("left", "folder"))
        for name in ["a", "b"] { try await files.writeFile(path("left", name), Data()) }
        recording = RecordingFileSystem(files)
        let onServer = InMemoryFileSystem(id: .connection(server.id))
        try await onServer.createDirectory(path("srv"))
        try await onServer.writeFile(path("srv", "readme"), Data())
        let transfers = TransferQueueModel(engine: engine.engine)
        let edits = RemoteEditRegistry(
            engine: engine.engine, transfers: transfers, connections: app.base.connections,
            system: RemoteEditSystem(
                open: { _, _ in throw VFSError.unsupported(operation: "open") }, isRunning: { _ in false },
                reveal: { _ in }, watch: { _ in AsyncStream { $0.finish() } }),
            stat: { file, _ in
                Entry(
                    name: file.path.components.last!, kind: .file, size: 1, isHidden: false, backendSpecific: [:])
            },
            store: folder.appending(path: "edits.json"), clock: ManualClock(), now: { .distantPast })
        var services = testServices(recording, home: try path("home"), library: { [app] _ in app.library })
            .reaching { _ in onServer }
        services.transferLists = { [folder] in TransferListStore(directory: folder) }
        windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: services,
            transfers: transfers, prompts: app.base.queue, coordinator: app.base.coordinator, remoteEdits: edits,
            pasteboard: PasteboardModel(pasteboard),
            applications: Applications { _ in
                [CommandRow.someApp]
            } open: { [commands] _, app in
                commands.append(app.name)
            }, makeTerminal: NoScreen.init
        ) { [calls] in calls.append("open \($0.lastPathComponent)") }
        main = windows.window(windows.nextWindow())
        main.didOpen()
        windows.onOpenSync = { [syncWindows] in syncWindows.append($0) }
        windows.onAppCommand = { [commands] in commands.append($0.id) }
        window.fileCommands.isOneVolume = { _, _ in true }
        window.onQuickLook = { [calls] in calls.append("quickLook") }
        window.onFind = { [calls] in
            calls.append("find")
            return true
        }
        window.onShare = { [calls] in calls.append("share") }
        window.onCloseRequest = { [calls] in calls.append("close") }
        window.onGoToFolder = { [calls] in calls.append("goToFolder") }
        window.onCommandPalette = { [calls] in calls.append("palette") }
        window.onOpenContextMenu = { [calls] in calls.append("contextMenu") }
        try await until {
            tab.listing.state == .loaded && tab.capabilities != nil && window.remote?.saved.isEmpty == false
                && window.panes.second.currentTab.capabilities != nil
        }
        window.panes.first.addTab(TabModel(location: try location("right")))
        window.panes.first.selectTab(at: 0)
        tab.selection.select(name("a"))
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func value(_ effect: Effect) -> String {
        func ids(_ side: PaneSide) -> String {
            window.pane(side).tabs.map { "\(ObjectIdentifier($0))" }.joined(separator: " ")
        }
        let commands = window.fileCommands
        return switch effect {
        case .app: self.commands.values.joined(separator: " ")
        case .view: "\(calls.values) \(commands.rename != nil) \(commands.prompt != nil)"
        case .engine:
            "\((engine.requests + app.engine.requests).filter { $0 != .listJobs }.count)"
        case .pasteboard: "\(pasteboard.items.count) \(pasteboard.text ?? "") \(window.pasteboard.cut.count)"
        case .location: tab.location.path.typed
        case .otherLocation: window.panes.second.currentTab.location.path.typed
        case .tabs: ids(.first)
        case .otherTabs: ids(.second)
        case .currentTab: "\(window.panes.first.selectedTab)"
        case .selection: "\(tab.selection)"
        case .sort: "\(tab.sort)"
        case .viewMode: "\(tab.viewMode)"
        case .filter: "\(tab.hasOpenFilter)"
        case .listing: "\(recording.calls(.list).count)"
        case .measuring: "\(window.inspector?.isCalculating == true)"
        case .density: "\(window.density)"
        case .layout: "\(window.layout)"
        case .split: "\(window.paneSplit)"
        case .size: "\(window.listTextSize)"
        case .hiddenFiles: "\(window.showsHiddenFiles)"
        case .parentRow: "\(window.settings.showsParentFolderRow)"
        case .tabBar: "\(window.showsTabBar)"
        case .sidebar: "\(window.sidebarVisible)"
        case .inspector: "\(window.inspectorVisible)"
        case .panel: "\(String(describing: window.bottomPanel.tab))"
        case .region: "\(window.sidebarHasFocus) \(window.activePane)"
        case .activePane: "\(window.activePane)"
        case .connectSheet: "\(window.connectSheet != nil)"
        case .listSheet: "\(String(describing: window.transferListSheet))"
        case .renameSheet: "\(window.batchRename != nil)"
        case .patternSheet: "\(window.patternSelection != nil)"
        case .syncWindow: "\(syncWindows.values.count)"
        case .prepared: "\(window.prepared?.entries.count ?? 0)"
        }
    }

    private func showServer(_ states: ConnectionState...) async throws {
        app.base.connections.add(server.id)
        for state in states { _ = app.base.connections.change(server.id, to: state) }
        tab.navigate(to: try location("srv", in: .connection(server.id)))
        if states.last == .connected { try await until { tab.listing.entries.contains { $0.name == name("readme") } } }
        tab.selection.select(name("readme"))
    }

    /// Brings the window to where the command has something to do.
    func prepare(_ command: Command) async throws {
        switch command {
        case .back: tab.navigate(to: try location("right"))
        case .forward:
            tab.navigate(to: try location("right"))
            tab.goBack()
        case .paste, .moveItemHere:
            pasteboard.change(to: [.location(try location("right", "x"))])
            window.pasteboard.refresh()
        case .cancel: window.perform(.cut)
        case .batchRename: tab.selection = Selection(names: [name("a"), name("b")])
        case .calculateSize:
            tab.selection.select(name("folder"))
        case .toggleFocusRow: window.perform(.moveFocusRowDown)
        case .equalisePanes: window.paneSplit = 0.3
        case .setViewMode(let mode): tab.viewMode = mode == .list ? .icons : .list
        case .sortBy(let key): tab.sort.key = key == .name ? .size : .name
        case .setDensity(let density): window.density = Density.allCases.first { $0 != density }!
        case .setLayout(let layout): window.layout = layout == .single ? .sideBySide : .single
        case .editInExternalEditor, .disconnect, .openTerminalHere: try await showServer(.connecting, .connected)
        case .reconnect: try await showServer(.connecting, .connected, .disconnected(.requested))
        case .startPreparedTransfers, .saveTransferList, .manageTransferLists, .openTransferList:
            let prepared = try #require(window.prepared)
            await prepared.saved()
            prepared.add(.copy, [try location("left", "a")], to: try location("right"))
            if command != .startPreparedTransfers { try prepared.saveList(as: "List") }
            if case .openTransferList = command { prepared.remove(Set(prepared.entries)) }
        case .pauseAllTransfers: try await load(.running)
        case .resumeAllTransfers: try await load(.paused)
        case .clearCompletedTransfers: try await load(.completed)
        default: break
        }
    }

    func savePreset() async throws -> SyncPresetID {
        let setup = SyncSetup(left: try location("left"), right: try location("right"))
        let remote = try #require(window.remote)
        let id = try await remote.saveSyncPreset(setup.spec, as: "Preset", replacing: false)
        try await until { remote.syncPreset(id) != nil }
        return id
    }

    private func load(_ state: JobState) async throws {
        try await window.transfers?.load([transferJob(UUID(), state)], from: engine)
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_CommandCoverage {
    @Test("Every command changes a model or asks for something, or says that it is still to come", arguments: all)
    func effect(of command: Command) async throws {
        if command == .undo || command == .redo { return try await undo(command) }
        let desk = try await Desk()
        // The saved server of the fixture.
        var command = command
        if case .connect = command { command = .connect(desk.server.id) }
        if case .runSyncPreset = command { command = .runSyncPreset(try await desk.savePreset()) }
        try await desk.prepare(command)
        switch row(command) {
        case .later:
            #expect(desk.window.state(of: command).disabledReason != nil)
        case .does(let effect):
            #expect(desk.window.state(of: command).disabledReason == nil)
            let before = desk.value(effect)
            desk.window.perform(command)
            try await until { desk.value(effect) != before }
        }
    }

    private func undo(_ command: Command) async throws {
        let bench = try UndoBench()
        let (a, b) = (try location("a", "x"), try location("b", "x"))
        func item(_ from: Location, _ to: Location) -> JobItem {
            JobItem(
                id: 0, jobID: UUID(), kind: .file, action: .moveByRename, source: from, destination: to, size: 0,
                bytesDone: 0, state: .done, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil)
        }
        try await bench.run(
            .move(sources: [SourceRef(location: a)], destinationDirectory: try location("b")), [item(a, b)])
        let job = try await bench.press(.undo)
        guard command == .redo else { return }
        bench.end(job, [item(b, a)])
        try await bench.settle()
        _ = try await bench.press(.redo)
    }

    @Test("Every item of the menus and of the document is in the table once")
    func complete() {
        #expect(all.count > 100 && Set(all).count == all.count)
        #expect(Set(all.map(\.id)).count == all.count, "Two commands share an identifier")
    }
}
