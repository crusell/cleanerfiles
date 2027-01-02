import Foundation
import Observation
import VFS

/// The command palette of one window (ui.md section 9.10), from when it opens until it closes.
@MainActor @Observable public final class PaletteModel {
    public enum Action: Hashable, Sendable {
        case command(Command)
        /// By its item in the sidebar, which finds the folder again when it was moved.
        case favourite(SidebarItem.ID)
    }

    public struct Item: Identifiable, Equatable, Sendable {
        public let id: Action
        public let title: String
        /// Where a folder is, or the address of a server.
        public var detail: String?
        public var chord: KeyChord?
        public var state = CommandState.enabled
    }

    public struct Group: Identifiable, Equatable, Sendable {
        public enum Kind: Sendable { case recentCommands, commands, servers, recentFolders, folders, paths }

        public let id: Kind
        public let items: [Item]
    }

    public enum PathState: Equatable, Sendable {
        case ready, loading
        /// The server of the active pane is not connected. With its name.
        case offline(String)
        /// The folder cannot be read, or there is no such folder.
        case failed
    }

    static let groupLimit = 5
    /// As many as ⌘1 to ⌘9 reach.
    private static let pathLimit = 9
    private static let pause = Duration.milliseconds(150)

    public var text = "" {
        didSet { if text != oldValue { textChanged() } }
    }
    public private(set) var pathState = PathState.ready
    /// What the user has moved to. nil: the best match.
    private var chosen: Action?
    /// The folders that fit the last part of the path.
    private var listing: (parent: String, folder: Location, names: [FileName])?

    /// Called when a result runs, before it does, so that the focus is back in the window by then.
    @ObservationIgnored public var onClose: (() -> Void)?

    @ObservationIgnored private let window: MainWindow
    @ObservationIgnored private let title: @MainActor (Command, _ submenu: String?) -> String
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var listingFolder: Task<Void, Never>?
    /// Return came before the folder was read: run the best match then. Whether in the other pane.
    @ObservationIgnored private var runsWhenRead: Bool?

    private var model: WindowModel { window.model }

    /// `title` names a command, which belongs to a submenu or to none.
    public init(
        window: MainWindow, clock: some Clock<Duration> = ContinuousClock(),
        title: @escaping @MainActor (Command, _ submenu: String?) -> String
    ) {
        self.window = window
        self.title = title
        sleep = { try await clock.sleep(for: $0) }
    }

    deinit { listingFolder?.cancel() }

    // MARK: - Results

    /// "/" and "~" start a path in the file system of the active pane.
    public var isPath: Bool { text.hasPrefix("/") || text == "~" || text.hasPrefix("~/") }

    private var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    public var groups: [Group] { results.groups }

    /// What Return runs.
    public var selected: Item? { selection(in: results) }

    /// What the title of the selected item has after the typed text.
    public var completion: String? {
        let typed = isPath ? parts.name : text
        guard !typed.isEmpty, let title = selected?.title,
            let range = title.range(of: typed, options: [.anchored, .caseInsensitive])
        else { return nil }
        return String(title[range.upperBound...])
    }

    private struct Results {
        var groups: [Group]
        /// nil: the first item.
        var best: Action?
    }

    private func selection(in results: Results) -> Item? {
        let items = results.groups.flatMap(\.items)
        return items.first { $0.id == chosen } ?? items.first { $0.id == results.best } ?? items.first
    }

    private var results: Results {
        if isPath { return Results(groups: group(.paths, paths)) }
        if isBlank {
            let recent = window.recentCommands.commands
            let commands = commands.filter { item in recent.contains { item.id == .command($0) } }
                .sorted { first, second in
                    func place(_ item: Item) -> Int { recent.firstIndex { item.id == .command($0) }! }
                    return place(first) < place(second)
                }
            let folders = model.recentFolders.locations.filter { $0 != activeTab.location }.map(folder)
            return Results(
                groups: group(.recentCommands, commands)
                    + group(.recentFolders, Array(folders.prefix(Self.groupLimit))))
        }
        let ranked = [(Group.Kind.commands, commands), (.servers, servers), (.folders, folders)].map {
            ($0, ranked($1))
        }
        // Of equals, the one of the first group.
        let best = ranked.compactMap { $1.first }.enumerated().min {
            ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset)
        }
        return Results(groups: ranked.flatMap { group($0, $1.map(\.item)) }, best: best?.element.item.id)
    }

    private func group(_ kind: Group.Kind, _ items: [Item]) -> [Group] {
        items.isEmpty ? [] : [Group(id: kind, items: items)]
    }

    /// The best ones. What can run comes before what cannot, and the commands of macOS, which everybody knows, and the
    /// apps of Open With come after ours: "hid" is Show Hidden Files and not Hide.
    private func ranked(_ items: [Item]) -> [(rank: Int, item: Item)] {
        let matches = items.enumerated().compactMap { index, item -> (rank: Int, index: Int, item: Item)? in
            let inTitle = PaletteMatch(text, in: item.title)
            let inAddress = item.isServer ? item.detail.flatMap { PaletteMatch(text, in: $0) } : nil
            guard let match = [inTitle, inAddress].compactMap(\.self).min() else { return nil }
            let isLater =
                switch item.id {
                case .command(.openWith): true
                case .command(let command): command.isOfSystem
                default: false
                }
            return (match.rawValue * 4 + (item.state.isEnabled ? 0 : 2) + (isLater ? 1 : 0), index, item)
        }
        return matches.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(Self.groupLimit)
            .map { ($0.rank, $0.item) }
    }

    /// Every command that is not about one folder or server, in the order of the menus.
    private var commands: [Item] {
        func item(_ command: Command, in submenu: String? = nil) -> Item {
            Item(
                id: .command(command), title: title(command, submenu),
                chord: model.settings.shortcuts.chords(for: command).first, state: state(of: command))
        }
        let ofMenus = MenuBar.Menu.allCases.flatMap { MenuBar.groups(in: $0).joined() }.flatMap { entry in
            switch entry {
            case .command(let command): [item(command)]
            // These are servers and folders here.
            case .submenu("server.connect", _), .submenu("go.location", _): [Item]()
            case .submenu(let id, let fixed):
                model.commands(inSubmenu: id, or: fixed).map { item($0, in: id) }
            }
        }
        return ofMenus + (Command.ofSystem + Command.contextCommands).map { item($0) }
    }

    private var servers: [Item] {
        (window.remote?.saved ?? []).map { server in
            Item(
                id: .command(.connect(server.id)), title: server.name.isEmpty ? server.host : server.name,
                detail: server.user.map { "\($0)@\(server.host)" } ?? server.host)
        }
    }

    /// Each folder once: the favourites under their names, then the recent ones and those of the open tabs.
    private var folders: [Item] {
        let favourites = window.sidebar.sections.filter { $0.kind == .favourites }.flatMap(\.items)
        var seen = Set(favourites.compactMap(\.location))
        let tabs = (model.panes.first.tabs + model.panes.second.tabs).map(\.location)
        return favourites.map { favourite in
            Item(id: .favourite(favourite.id), title: favourite.name, detail: favourite.location.map(place))
        } + (model.recentFolders.locations + tabs).filter { seen.insert($0).inserted }.map(folder)
    }

    private func folder(_ location: Location) -> Item {
        Item(id: .command(.go(location)), title: location.path.name, detail: place(location))
    }

    /// The path, on a server after its name.
    private func place(_ location: Location) -> String {
        let server = location.fileSystem.connectionID.flatMap { window.remote?.connection($0)?.name }
        return (server.map { $0 + ":" } ?? "") + location.path.typed
    }

    // MARK: - Paths

    /// The folder to list, and the start of a name in it.
    private var parts: (parent: String, name: String) {
        guard let slash = text.lastIndex(of: "/") else { return (text, "") }
        return (String(text[...slash]), String(text[text.index(after: slash)...]))
    }

    private var activeTab: TabModel { model.pane(model.activePane).currentTab }

    /// The folder itself comes first until a name is typed.
    private var paths: [Item] {
        let (parent, name) = parts
        guard let listing, listing.parent == parent else { return [] }
        let children = listing.names.filter { $0.display.starts(like: name) }.compactMap { name -> Item? in
            (try? listing.folder.path.appending(name)).map {
                Item(
                    id: .command(.go(Location(fileSystem: listing.folder.fileSystem, path: $0))), title: name.display)
            }
        }
        let folder = name.isEmpty ? [Item(id: .command(.go(listing.folder)), title: parent)] : []
        return Array((folder + children).prefix(Self.pathLimit))
    }

    private func textChanged() {
        chosen = nil
        runsWhenRead = nil
        listingFolder?.cancel()
        guard isPath else {
            (listing, pathState) = (nil, .ready)
            return
        }
        pathState = .loading
        let (parent, name) = parts
        listingFolder = Task { [weak self, sleep] in
            do { try await sleep(Self.pause) } catch { return }
            await self?.list(parent, startingWith: name)
        }
    }

    private func list(_ parent: String, startingWith name: String) async {
        let folder = window.folder(model.activePane)
        let id = folder.tab.location.fileSystem
        // First of all: the engine would connect for it.
        guard id.isReachable(through: window.remote) else { return finish(.offline(folder.serverName ?? "")) }
        do {
            let path = try await folder.path(typed: parent)
            guard let fileSystem = window.services.fileSystem(id) else { return finish(.failed) }
            var names: [FileName] = []
            var typedLink: FileName?
            let showsHidden = model.showsHiddenFiles || name.hasPrefix(".")
            for try await batch in fileSystem.list(path) {
                for entry in batch {
                    let isTyped = entry.name.display == name
                    if entry.isFolder,
                        isTyped || (showsHidden || !entry.isHidden) && entry.name.display.starts(like: name)
                    {
                        names.append(entry.name)
                    } else if entry.kind == .symlink, isTyped {
                        typedLink = entry.name
                    }
                }
            }
            // To look where every link leads would take a call for each.
            if let typedLink,
                try await fileSystem.stat(path.appending(typedLink), followSymlinks: true).kind == .directory
            {
                names.append(typedLink)
            }
            guard !Task.isCancelled else { return }
            names.sort { first, second in
                // Another one can differ only in case.
                if (first.display == name) != (second.display == name) { return first.display == name }
                return first.display.localizedStandardCompare(second.display) == .orderedAscending
            }
            listing = (parent, Location(fileSystem: id, path: path), names)
            finish(.ready)
        } catch {
            finish(.failed)
        }
    }

    private func finish(_ state: PathState) {
        guard !Task.isCancelled else { return }
        if state != .ready { listing = nil }
        pathState = state
        if let inOtherPane = runsWhenRead {
            runsWhenRead = nil
            run(inOtherPane: inOtherPane)
        }
    }

    /// Goes on typing in the selected folder.
    public func acceptCompletion() {
        guard isPath, let listing, let selected, case .command(.go(let location)) = selected.id else { return }
        if location == listing.folder {
            if !text.hasSuffix("/") { text += "/" }
        } else {
            text = (parts.parent.hasSuffix("/") ? parts.parent : parts.parent + "/") + selected.title + "/"
        }
    }

    // MARK: - Choosing

    /// Stops at the ends.
    public func moveSelection(by step: Int) {
        let results = results
        let items = results.groups.flatMap(\.items)
        guard let current = selection(in: results), let index = items.firstIndex(of: current) else { return }
        chosen = items[min(max(index + step, 0), items.count - 1)].id
    }

    /// ⌘1 to ⌘9. Counted from 0.
    public func run(at index: Int) {
        let items = groups.flatMap(\.items)
        if items.indices.contains(index) { run(items[index]) }
    }

    /// The selected item, or the folder that is typed when there is none. An item that is disabled stays as it is.
    public func run(inOtherPane: Bool = false) {
        if pathState == .loading {
            // What is selected is from the folders of an earlier text.
            runsWhenRead = inOtherPane
        } else if let selected {
            run(selected, inOtherPane: inOtherPane)
        } else if isPath {
            goToTypedFolder(inOtherPane: inOtherPane)
        }
    }

    public func run(_ item: Item, inOtherPane: Bool = false) {
        switch item.id {
        case .favourite(let id):
            close()
            Task { [window] in await window.open(id, in: inOtherPane ? .otherPane : .activePane) }
        case .command(let command):
            if inOtherPane { return runInOtherPane(command) }
            if state(of: command).isEnabled { finish(with: command) }
        }
    }

    /// A folder or server opens there, as from the sidebar. Any other command is for the active pane, so that changes.
    private func runInOtherPane(_ command: Command) {
        let other = model.activePane.other
        switch command {
        case .go(let location):
            close()
            model.pane(other).currentTab.open(location)
        case .connect(let id):
            guard let server = window.remote?.connection(id) else { return }
            close()
            Task { [window] in await window.open(server, isSaved: true, in: .otherPane) }
        case _ where isForTextField(command): finish(with: command)
        default:
            model.activePane = other
            if model.state(of: command).isEnabled {
                finish(with: command)
            } else {
                model.activePane = other.other
            }
        }
    }

    private func finish(with command: Command) {
        switch command {
        case .go, .connect: break
        default: window.recentCommands.add(command)
        }
        close()
        if isForTextField(command) { model.onAppCommand?(command) } else { model.perform(command) }
    }

    private func state(of command: Command) -> CommandState {
        isForTextField(command) ? .enabled : model.state(of: command)
    }

    /// The menu items of macOS for text go to the field that had the keyboard, and the same commands of ours are for
    /// files.
    private func isForTextField(_ command: Command) -> Bool {
        model.keyFocus == .text && [.undo, .redo, .cut, .copy, .paste, .selectAll].contains(command)
    }

    /// As Go to Folder… does, but only to a folder that is there.
    private func goToTypedFolder(inOtherPane: Bool) {
        let (folder, text) = (window.folder(model.activePane), text)
        let id = folder.tab.location.fileSystem
        guard id.isReachable(through: window.remote), let fileSystem = window.services.fileSystem(id) else { return }
        let state = pathState
        pathState = .loading
        listingFolder = Task { [weak self] in
            let path = try? await folder.path(typed: text)
            var entry: Entry?
            if let path { entry = try? await fileSystem.stat(path, followSymlinks: true) }
            guard !Task.isCancelled, let self else { return }
            (pathState, runsWhenRead) = (state, nil)
            guard let path, entry?.kind == .directory else { return }
            run(self.folder(Location(fileSystem: id, path: path)), inOtherPane: inOtherPane)
        }
    }

    private func close() {
        listingFolder?.cancel()
        onClose?()
    }
}

extension PaletteModel.Item {
    fileprivate var isServer: Bool { if case .command(.connect) = id { true } else { false } }
}

extension String {
    fileprivate func starts(like text: String) -> Bool {
        text.isEmpty || range(of: text, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
    }
}
