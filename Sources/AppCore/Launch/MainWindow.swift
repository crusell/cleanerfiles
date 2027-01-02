import Foundation
import LocalFS
import VFS

/// A main window with what lists its two panes. Whoever shows the window keeps it alive.
@MainActor
public final class MainWindow {
    public let model: WindowModel
    public let folders: (first: PaneFolder, second: PaneFolder)
    public let sidebar: SidebarModel
    public let searchField: SearchFieldModel
    /// The same one in all windows.
    public let eject: EjectModel
    /// All three the same in all windows. nil where nothing asks.
    public let prompts: PromptQueue?
    public let conflicts: ConflictModel?
    public let coordinator: PromptCoordinator?
    /// The same one in all windows. nil where nothing connects.
    public let remote: RemoteConnections?
    let services: FolderServices
    /// Those of all windows.
    fileprivate(set) var recentCommands = RecentCommands()
    private let openFile: @MainActor (URL) -> Void
    private let store: WindowStore?
    /// Puts the window in front of the others, also when it is in the Dock.
    public var onBringToFront: (() -> Void)?
    fileprivate var onOpened: ((MainWindow) -> Void)?

    init(
        model: WindowModel, services: FolderServices, sidebar: SidebarModel, eject: EjectModel, store: WindowStore?,
        prompts: PromptQueue?, conflicts: ConflictModel?, coordinator: PromptCoordinator?,
        remote: RemoteConnections?, openFile: @escaping @MainActor (URL) -> Void
    ) {
        self.model = model
        self.store = store
        folders = (
            PaneFolder(window: model, side: .first, services: services, remote: remote),
            PaneFolder(window: model, side: .second, services: services, remote: remote)
        )
        self.services = services
        self.sidebar = sidebar
        self.eject = eject
        self.prompts = prompts
        self.conflicts = conflicts
        self.coordinator = coordinator
        self.remote = remote
        searchField = SearchFieldModel(window: model)
        self.openFile = openFile
        model.onOpen = { [weak self] in self?.openSelection() }
        model.remote = remote
        model.onConnect = { [weak self] id in
            guard let self, let connection = self.remote?.connection(id) else { return }
            Task { await self.open(connection, isSaved: true) }
        }
        model.fileCommands.fileSystem = services.fileSystem
        model.fileCommands.mountPoints = { [weak folder = folders.first] in
            folder.map { Set($0.volumeNames.keys) } ?? []
        }
        model.fileCommands.isConnected = { [coordinator] in
            switch $0 {
            case .local: true
            case .connection(let id): coordinator?.connections.states[id] == .connected
            case .archive: false
            }
        }
        model.inspector = InspectorModel(
            window: model, services: services, connections: coordinator?.connections)
    }

    public func folder(_ side: PaneSide) -> PaneFolder {
        side == .first ? folders.first : folders.second
    }

    /// The window is on the screen.
    public func didOpen() {
        store?.opened(model)
        prompts?.windowOpened(model.id)
        onOpened?(self)
    }

    public func didBecomeKey() {
        store?.becameKey(model.id)
        prompts?.windowBecameFront(model.id)
        model.undo.checkObstacles()
    }

    /// The user has closed the window, or the app quits.
    public func willClose() {
        store?.closed(model.id)
        model.undo.clear()
        model.terminals?.closeAll(in: model.id)
        eject.windowClosed(model.id)
        prompts?.windowClosed(model.id)
    }

    /// Where the favourite leads now. nil when the folder is missing.
    package func favouriteFolder(_ id: SidebarItem.ID) async -> Location? { await sidebar.locate(id) }

    public enum Target: Sendable { case activePane, newTab, otherPane }

    /// Opens an item of the sidebar and moves the focus to the active pane. A folder that the tab has already only ends
    /// its search. Does nothing when the pane has gone elsewhere before the folder was found.
    public func open(_ item: SidebarItem.ID, in target: Target = .activePane) async {
        let pane = model.pane(target == .otherPane ? model.activePane.other : model.activePane)
        if case .tag(let index) = item {
            if let tag = sidebar.tag(index) { show(tag, in: pane, newTab: target == .newTab) }
            return
        }
        if case .server(let id) = item {
            guard let connection = sidebar.server(id) else { return }
            let tab = pane.currentTab
            // A connected server that the active tab shows already keeps its folder.
            if target == .activePane, tab.location.fileSystem == .connection(id), remote?.state(of: id) == .connected {
                tab.open(tab.location)
                model.onFocusFileView?()
            } else {
                await open(connection, isSaved: true, in: target)
            }
            return
        }
        let (tab, visit) = (pane.currentTab, pane.currentTab.visit)
        guard let location = await sidebar.locate(item), pane.currentTab === tab, tab.visit == visit else { return }
        if target == .newTab {
            pane.addTab(model.settings.newTab(at: location))
        } else {
            tab.open(location)
        }
        model.onFocusFileView?()
    }

    /// Goes to the folder in the active pane and brings the window to the front.
    func show(_ location: Location) {
        model.perform(.go(location))
        model.onFocusFileView?()
        onBringToFront?()
    }

    /// The items with a tag are local ones, so the tab under them has to be in a local folder.
    private func show(_ tag: String, in pane: PaneModel, newTab: Bool) {
        var location = pane.currentTab.location
        if location.fileSystem != .local { location = Location(fileSystem: .local, path: services.homeFolder) }
        if newTab {
            pane.addTab(model.settings.newTab(at: location))
        } else if pane.currentTab.location != location {
            pane.currentTab.navigate(to: location)
        }
        pane.currentTab.showItems(taggedWith: tag)
        model.onFocusFileView?()
    }

    /// Opens the selected files in their default apps. A symbolic link to a folder is entered if nothing else is
    /// selected, and keeps its own path (local-files.md section 2.4).
    private func openSelection() {
        let tab = model.pane(model.activePane).currentTab
        let (location, visit, entries) = (tab.location, tab.visit, tab.selectedEntries)
        guard location.fileSystem.isReachable(through: remote),
            let fileSystem = services.fileSystem(location.fileSystem)
        else { return }
        // Now, because the tab can show something else by the time the task runs.
        let items = entries.filter { !$0.isFolder }.compactMap { entry in tab.path(of: entry).map { (entry, $0) } }
        Task {
            for (entry, path) in items {
                // A link that leads nowhere is left to macOS, which says so.
                if entry.kind == .symlink, let target = try? await fileSystem.stat(path, followSymlinks: true),
                    target.isFolder
                {
                    if entries.count == 1, tab.visit == visit {
                        tab.navigate(to: Location(fileSystem: location.fileSystem, path: path))
                    }
                } else if location.fileSystem == .local, let url = fileURL(path) {
                    openFile(url)
                }
            }
        }
    }
}

/// The main windows by the identifier of their scene.
@MainActor
public final class MainWindows {
    private struct Weak {
        weak var window: MainWindow?
    }

    private var windows: [WindowID: Weak] = [:]
    private var launchFolders: LaunchFolders?
    /// nil when windows are not stored.
    private let store: WindowStore?
    /// The windows of the last run that are still to be opened.
    private var toRestore: [WindowID]
    private let sidebar: SidebarModel
    private let recentFolders = RecentFolders()
    public let settings: SettingsModel
    private let services: FolderServices
    private let transfers: TransferQueueModel?
    private let prompts: PromptQueue?
    private let conflicts: ConflictModel?
    private let coordinator: PromptCoordinator?
    private let remote: RemoteConnections?
    private let terminals: TerminalSessionModel?
    private let previews: QuickLookCache?
    private let remoteEdits: RemoteEditRegistry?
    private let pasteboard: PasteboardModel
    private let staging: DropStaging?
    private let springClock: any Clock<Duration>
    private let openFile: @MainActor (URL) -> Void
    /// Read from its file when the first window opens.
    private lazy var prepared = transfers.map { transfers in
        PreparedTransfersModel(
            transfers: transfers, store: services.transferLists(), fileSystem: services.fileSystem,
            savedConnections: { [sidebar] in try? await sidebar.savedConnections() },
            isConnected: { [remote] in $0.isReachable(through: remote) }, settings: settings)
    }
    /// Opens another window, or the first one if that is not there yet.
    public var onNewWindow: (() -> Void)?
    /// Carries out a command that is for the app and not for one window. Set as `onNewWindow` is.
    public var onAppCommand: ((Command) -> Void)?
    private let recentCommands = RecentCommands()
    private var hasOpenedWindow = false
    /// An app that has just been launched opens a window by itself. Whether SwiftUI does so for a service too is not
    /// documented.
    var waitForLaunchWindow: () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    private var newWindow = WindowID()
    /// The tabs that windows still to be opened begin with.
    private var tabsForNewWindows: [WindowID: TabModel] = [:]
    /// Those of Open With.
    public let applications: Applications
    /// The folder that the next window which opens goes to.
    private var folderForNextWindow: Location?
    private lazy var folderSizes = transfers.map { FolderSizes(measureTree: $0.measureTree) }
    private lazy var eject = EjectModel(
        transfers: transfers, leave: { [weak self] in self?.leave(volume: $0) }, eject: services.eject)

    /// The open sync windows. nil without an engine.
    public private(set) lazy var sync: SyncSessions? = transfers.map { transfers in
        SyncSessions(
            transfers: transfers, remote: remote, fileSystem: services.fileSystem,
            mainWindows: { [weak self] in
                self?.prompts?.openWindows.filter { self?.windows[$0]?.window != nil } ?? []
            })
    }
    /// Shows the window of a session that has just begun.
    public var onOpenSync: ((SyncSessionID) -> Void)?
    /// The model of the Connections window. nil where nothing connects.
    public private(set) lazy var connections: ConnectionsModel? = coordinator.map { coordinator in
        ConnectionsModel(
            list: ConnectionListModel(library: sidebar.library, coordinator: coordinator),
            test: ConnectionTestModel(coordinator: coordinator), coordinator: coordinator,
            window: { [weak self] in self?.frontmost })
    }

    /// For the sheet of Manage Known Hosts…. nil where nothing connects.
    public func makeKnownHosts() -> KnownHostsModel? { coordinator.map(KnownHostsModel.init) }

    /// `tags` are the names of the system's labels, and `openFile` opens a file in its default app. AppCore does not
    /// import AppKit. The windows are kept in `defaults`, but not when the arguments name the folders to open. The
    /// settings are kept there in either case, unless they are given.
    public init(
        arguments: [String], services: FolderServices = .system, tags: [String] = [], defaults: UserDefaults? = nil,
        settings: SettingsModel? = nil, transfers: TransferQueueModel? = nil, prompts: PromptQueue? = nil,
        conflicts: ConflictModel? = nil,
        coordinator: PromptCoordinator? = nil, previews: QuickLookCache? = nil,
        remoteEdits: RemoteEditRegistry? = nil,
        pasteboard: PasteboardModel = PasteboardModel(),
        staging: DropStaging? = nil, springClock: any Clock<Duration> = ContinuousClock(),
        applications: Applications = Applications(),
        makeTerminal: (@MainActor () -> any TerminalScreen)? = nil, openFile: @escaping @MainActor (URL) -> Void
    ) {
        self.applications = applications
        launchFolders = LaunchFolders(arguments: arguments, homeFolder: services.homeFolder)
        store = launchFolders == nil ? defaults.map { WindowStore($0) } : nil
        let settings = settings ?? SettingsModel(defaults)
        self.settings = settings
        if settings.newWindows == .homeFolders { store?.removeAll() }
        toRestore = store?.storedWindows() ?? []
        let sidebar = SidebarModel(services: services, tags: tags)
        self.sidebar = sidebar
        remote = coordinator.map { RemoteConnections(coordinator: $0, library: sidebar.library) }
        self.services = services
        self.transfers = transfers
        self.prompts = prompts
        self.conflicts = conflicts
        self.coordinator = coordinator
        terminals = remote.flatMap { remote in
            makeTerminal.map { TerminalSessionModel(remote: remote, makeScreen: $0) }
        }
        self.previews = previews
        self.remoteEdits = remoteEdits
        self.pasteboard = pasteboard
        self.staging = staging
        self.springClock = springClock
        self.openFile = openFile
        if let remoteEdits { remote?.beforeDisconnect = { await remoteEdits.endAll(on: $0) } }
        // The sidebar has the app's one connection library open.
        coordinator?.certificatePins = sidebar
        coordinator?.acknowledgements = sidebar
        coordinator?.settings = settings
        followSettings()
    }

    /// For a window that nobody has asked for: the first of the last run, or a new one. SwiftUI can ask more than once
    /// for the same window, and so can `onNewWindow`, so a new one is the same until it has opened.
    public func nextWindow() -> WindowID { toRestore.first ?? newWindow }

    /// The other windows of the last run, once.
    public func otherWindows() -> [WindowID] {
        defer { toRestore = [] }
        return toRestore.filter { windows[$0]?.window == nil }
    }

    /// The connections that are saved on this Mac. Throws when they could not be read.
    public func savedConnections() async throws -> Set<ConnectionID> { try await sidebar.savedConnections() }

    public func appWillQuit() { store?.appWillQuit() }

    /// The same window for as long as somebody holds it. One of the last run is as it was. The first one gets the folders
    /// of the launch arguments, and any other the home folder.
    public func window(_ id: WindowID) -> MainWindow {
        if let window = windows[id]?.window { return window }
        let window = MainWindow(
            model: model(id), services: services, sidebar: sidebar, eject: eject, store: store,
            prompts: prompts, conflicts: conflicts, coordinator: coordinator, remote: remote, openFile: openFile)
        window.model.prepared = prepared
        window.model.terminals = terminals
        window.model.previews = previews
        window.model.remoteEdits = remoteEdits
        window.model.isInOpenTab = { [weak self] id in
            self?.openTabs.contains { $0.location.fileSystem.connectionID == id } ?? false
        }
        window.model.folderSizes = folderSizes
        if sync != nil {
            window.model.onSync = { [weak self, weak model = window.model] in self?.sync($0, from: model) }
        }
        window.model.applications = applications
        window.model.onTabForNewWindow = { [weak self] in self?.openWindow(with: $0) }
        window.recentCommands = recentCommands
        window.model.onAppCommand = { [weak self] in self?.onAppCommand?($0) }
        window.onOpened = { [weak self] in self?.opened($0) }
        windows = windows.filter { $0.value.window != nil }
        windows[id] = Weak(window: window)
        return window
    }

    private func sync(_ preset: SyncPresetID?, from window: WindowModel?) {
        guard let sync, let window else { return }
        let session =
            if let preset {
                sync.begin(preset: preset, from: window.id)
            } else {
                sync.begin(
                    left: window.panes.first.currentTab.location, right: window.panes.second.currentTab.location,
                    from: window.id)
            }
        if let session { onOpenSync?(session) }
    }

    /// The window has an identifier of its own, so that it is none that already waits to open.
    private func openWindow(with tab: TabModel) {
        newWindow = WindowID()
        tabsForNewWindows[newWindow] = tab
        onNewWindow?()
    }

    private func opened(_ window: MainWindow) {
        hasOpenedWindow = true
        if window.model.id == newWindow { newWindow = WindowID() }
        guard let folder = folderForNextWindow else { return }
        folderForNextWindow = nil
        window.show(folder)
    }

    /// Shows what another app has selected (ui.md section 12): the first folder, or else the folder that the first item is
    /// in. In the active pane of the front window, or in a new window when there is none.
    public func open(_ items: [URL]) async {
        guard let path = await services.folder(toShow: items) else { return }
        let location = Location(fileSystem: .local, path: path)
        if let id = prompts?.openWindows.first, let window = windows[id]?.window { return window.show(location) }
        folderForNextWindow = location
        if !hasOpenedWindow { await waitForLaunchWindow() }
        if folderForNextWindow != nil { onNewWindow?() }
    }

    private func model(_ id: WindowID) -> WindowModel {
        let springLoading = SpringLoading(clock: springClock, settings: settings)
        if let snapshot = store?.snapshot(of: id) {
            let window = WindowModel(
                snapshot, id: id, homeFolder: services.homeFolder, recentFolders: recentFolders, settings: settings,
                transfers: transfers, pasteboard: pasteboard, staging: staging, springLoading: springLoading)
            for tab in window.panes.first.tabs + window.panes.second.tabs { tab.foldersFirst = settings.foldersFirst }
            return window
        }
        let movedTab = tabsForNewWindows.removeValue(forKey: id)
        let showsHiddenFiles = movedTab?.listing.arrangement.showsHiddenFiles
        defer { launchFolders = nil }
        func pane(_ path: VFSPath?) -> PaneModel {
            PaneModel(tab: settings.newTab(at: Location(fileSystem: .local, path: path ?? services.homeFolder)))
        }
        let window = WindowModel(
            id: id, first: movedTab.map(PaneModel.init) ?? pane(launchFolders?.left),
            second: pane(launchFolders?.right),
            homeFolder: services.homeFolder, recentFolders: recentFolders, settings: settings,
            transfers: transfers, pasteboard: pasteboard, staging: staging, springLoading: springLoading)
        WindowDefaults(settings).apply(to: window)
        // The tab stays as it was.
        if let showsHiddenFiles { window.showsHiddenFiles = showsHiddenFiles }
        return window
    }

    /// Brings the open windows in line with a setting that changes.
    private func followSettings() {
        let old = WindowDefaults(settings)
        track(for: self) {
            _ = (WindowDefaults(settings), settings.foldersFirst)
        } onChange: { windows in
            Task { [weak windows] in
                guard let windows else { return }
                let new = WindowDefaults(windows.settings)
                for window in windows.open { new.apply(to: window.model, changedFrom: old) }
                for tab in windows.openTabs where tab.foldersFirst != windows.settings.foldersFirst {
                    tab.foldersFirst = windows.settings.foldersFirst
                }
                windows.followSettings()
            }
        }
    }

    // MARK: - All windows

    private var open: [MainWindow] { windows.values.compactMap(\.window) }

    private var frontmost: MainWindow? { prompts?.openWindows.lazy.compactMap { self.windows[$0]?.window }.first }

    private var openTabs: [TabModel] { open.flatMap { $0.model.panes.first.tabs + $0.model.panes.second.tabs } }

    /// The listings of every tab, those of its columns too, with the file system of its folder.
    public var openListings: [(fileSystem: FileSystemID, listing: ListingModel)] {
        openTabs.flatMap { tab in tab.listings.map { (tab.location.fileSystem, $0) } }
    }

    /// Reads these folders again in every pane that shows one of them.
    public func directoriesChanged(_ directories: [Location]) {
        let directories = Set(directories)
        for directory in directories { folderSizes?.drop(around: directory) }
        for window in open {
            window.folders.first.directoriesChanged(directories)
            window.folders.second.directoriesChanged(directories)
        }
    }

    /// Sends every tab that is on the volume with this mount point to the home folder.
    func leave(volume: VFSPath) {
        let home = Location(fileSystem: .local, path: services.homeFolder)
        for tab in openTabs
        where tab.location.fileSystem == .local && tab.location.path.components.starts(with: volume.components) {
            tab.navigate(to: home)
        }
    }
}
