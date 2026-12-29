import ConnectionStore
import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Real folders below `root`, because bookmarks need them, and a library in a folder beside them.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_Sidebar {
    private let root: URL
    private let home: VFSPath
    private let mounted = AsyncStream.makeStream(of: [VFSPath: MountedVolume].self)
    private let ejected = Recorder<VFSPath>()
    private var store: URL { root.appending(path: "store") }

    init() throws {
        // As macOS spells it: a bookmark leads to /private/var, not to /var.
        let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporary) }
        root = URL(filePath: String(cString: temporary)).appending(path: "cfm-sidebar-\(UUID().uuidString)")
        home = try DiskFileSystem.path(root.path).appending("home")
        for folder in ["store", "home/Desktop", "home/one", "home/two"] { try create(folder) }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func create(_ folder: String) throws {
        try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
    }

    private func move(_ folder: String, to other: String) throws {
        try FileManager.default.moveItem(at: root.appending(path: folder), to: root.appending(path: other))
    }

    private func services() -> FolderServices {
        testServices(
            InMemoryFileSystem(id: .local), home: home, volumes: { [stream = mounted.stream] in stream },
            library: { [store] in try ConnectionLibrary(directory: store, defaultFavourites: $0) },
            eject: { [ejected] in ejected.append($0) })
    }

    private func inHome(_ names: String...) throws -> Location {
        Location(fileSystem: .local, path: try VFSPath(components: home.components + names.map(name)))
    }

    private func items(_ kind: SidebarSection.Kind, of sidebar: SidebarModel) -> [SidebarItem] {
        sidebar.sections.first { $0.kind == kind }?.items ?? []
    }

    private func names(_ sidebar: SidebarModel, _ kind: SidebarSection.Kind = .favourites) -> [String] {
        items(kind, of: sidebar).map(\.name)
    }

    /// Waits for the favourites.
    private func expect(_ sidebar: SidebarModel, _ names: [String]) async throws {
        try await observed({ self.names(sidebar) }, where: { $0 == names })
    }

    /// With the favourites one and two only.
    private func sidebar() async throws -> SidebarModel {
        try storeNoFavourites()
        let sidebar = SidebarModel(services: services())
        await sidebar.addFavourite(try inHome("one"))
        await sidebar.addFavourite(try inHome("two"))
        try await expect(sidebar, ["one", "two"])
        return sidebar
    }

    private func storeNoFavourites() throws {
        try encodeStoreData([FavouriteFolder]()).write(to: store.appending(path: "favourites.json"))
    }

    private func id(_ index: Int, of sidebar: SidebarModel) throws -> UUID {
        guard case .favourite(let id) = items(.favourites, of: sidebar)[index].id else {
            throw VFSError.unsupported(operation: "id")
        }
        return id
    }

    // MARK: - Sections

    @Test("Favourites, Locations and Tags come in this order")
    func sections() async throws {
        let sidebar = SidebarModel(services: services(), tags: ["Red", "Blue"])
        #expect(sidebar.sections.map(\.kind) == [.favourites, .locations, .tags])
        #expect(names(sidebar, .tags) == ["Red", "Blue"])
        #expect(items(.tags, of: sidebar).allSatisfy { $0.location == nil })
    }

    @Test("A volume appears and disappears with its mount, and the startup volume is the first")
    func volumes() async throws {
        let sidebar = SidebarModel(services: services())
        let root = MountedVolume(name: "Macintosh HD")
        let (zip, disk) = (try location("Volumes", "zip").path, try location("Volumes", "Disk 2").path)
        func mount(_ volumes: [VFSPath: MountedVolume], _ expected: [String]) async throws {
            mounted.continuation.yield(volumes)
            try await observed({ self.names(sidebar, .locations) }, where: { $0 == expected })
        }
        try await mount([.root: root], ["Macintosh HD"])
        try await mount(
            [.root: root, zip: MountedVolume(name: "zip", canEject: true), disk: MountedVolume(name: "Disk 2")],
            ["Macintosh HD", "Disk 2", "zip"])
        #expect(items(.locations, of: sidebar).map(\.canEject) == [false, false, true])
        #expect(sidebar.item(at: Location(fileSystem: .local, path: zip)) == .volume(zip))
        await sidebar.eject(zip)
        #expect(ejected.values == [zip])
        try await mount([.root: root], ["Macintosh HD"])
    }

    @Test("Only the folder of an item itself matches it")
    func matching() async throws {
        let sidebar = try await sidebar()
        #expect(sidebar.item(at: try inHome("two")) == .favourite(try id(1, of: sidebar)))
        #expect(sidebar.item(at: try inHome("two", "inner")) == nil)
        let remote = Location(fileSystem: .connection(UUID()), path: try inHome("two").path)
        #expect(sidebar.item(at: remote) == nil)
        #expect(!sidebar.canAddFavourite(remote))
    }

    @Test("A tag has its name at its place, and a name has its item")
    func tags() {
        let sidebar = SidebarModel(services: services(), tags: ["Red", "Blue"])
        #expect(sidebar.tag(1) == "Blue")
        #expect(sidebar.tag(2) == nil)
        #expect(sidebar.tag(-1) == nil)
        #expect(sidebar.item(taggedWith: "Blue") == .tag(1))
        #expect(sidebar.item(taggedWith: "Green") == nil)
    }

    // MARK: - Favourites

    @Test("The first launch has the default favourites, and an emptied list stays empty")
    func defaults() async throws {
        let sidebar = SidebarModel(services: services())
        try await expect(sidebar, ["home", "Desktop", "Documents", "Downloads"])
        #expect(items(.favourites, of: sidebar)[1].location == (try inHome("Desktop")))
        for id in try (0..<4).map({ try id($0, of: sidebar) }) { await sidebar.removeFavourite(id) }
        try await expect(sidebar, [])

        let next = SidebarModel(services: services())
        await next.addFavourite(try inHome("one"))
        try await expect(next, ["one"])
    }

    @Test("Favourites are added once, moved and removed, and the next launch has them")
    func editing() async throws {
        let sidebar = try await sidebar()
        #expect(!sidebar.canAddFavourite(try inHome("one")))
        await sidebar.addFavourite(try inHome("one"))
        await sidebar.addFavourite(try inHome("no such folder"))
        await sidebar.addFavourite(Location(fileSystem: .local, path: self.home))
        try await expect(sidebar, ["one", "two", "home"])
        let (two, home) = (try id(1, of: sidebar), try id(2, of: sidebar))
        await sidebar.moveFavourite(home, to: 0)
        try await expect(sidebar, ["home", "one", "two"])
        await sidebar.moveFavourite(home, to: 1)
        await sidebar.removeFavourite(two)
        try await expect(sidebar, ["one", "home"])
        try await expect(SidebarModel(services: services()), ["one", "home"])
    }

    @Test("A favourite follows its folder when that is renamed or moved")
    func renamed() async throws {
        let sidebar = try await sidebar()
        try move("home/one", to: "home/new name")
        #expect(await sidebar.locate(.favourite(try id(0, of: sidebar))) == (try inHome("new name")))
        try await expect(sidebar, ["new name", "two"])
        #expect(items(.favourites, of: sidebar)[0].location == (try inHome("new name")))

        // From the bookmark that was stored after the first move.
        try move("home/new name", to: "home/two/again")
        let next = SidebarModel(services: services())
        try await expect(next, ["new name", "two"])
        #expect(await next.locate(.favourite(try id(0, of: next))) == (try inHome("two", "again")))
    }

    @Test("A folder that has taken the old name wins")
    func replaced() async throws {
        let sidebar = try await sidebar()
        try move("home/one", to: "home/new name")
        try create("home/one")
        #expect(await sidebar.locate(.favourite(try id(0, of: sidebar))) == (try inHome("one")))
    }

    @Test("A favourite whose folder is gone says so until the folder is back at its path")
    func missing() async throws {
        let sidebar = try await sidebar()
        let item = SidebarItem.ID.favourite(try id(0, of: sidebar))
        try FileManager.default.removeItem(at: root.appending(path: "home/one"))
        #expect(await sidebar.locate(item) == nil)
        #expect(items(.favourites, of: sidebar).map(\.isMissing) == [true, false])
        try create("home/one")
        #expect(await sidebar.locate(item) == (try inHome("one")))
        #expect(items(.favourites, of: sidebar).map(\.isMissing) == [false, false])
    }

    @Test("A folder in the Trash is gone")
    func trashed() async throws {
        let sidebar = try await sidebar()
        try create("home/.Trash")
        try move("home/one", to: "home/.Trash/one")
        #expect(await sidebar.locate(.favourite(try id(0, of: sidebar))) == nil)
    }

    @Test("A favourite that is a symbolic link keeps its own path")
    func symlink() async throws {
        let sidebar = try await sidebar()
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "home/link"), withDestinationURL: root.appending(path: "home/two"))
        await sidebar.addFavourite(try inHome("link"))
        try await expect(sidebar, ["one", "two", "link"])
        #expect(await sidebar.locate(.favourite(try id(2, of: sidebar))) == (try inHome("link")))
    }

    @Test("A symbolic link is followed to its new target and stays the favourite")
    func retargetedSymlink() async throws {
        let sidebar = try await sidebar()
        let link = root.appending(path: "home/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "home/one"))
        await sidebar.addFavourite(try inHome("link"))
        try await expect(sidebar, ["one", "two", "link"])
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appending(path: "home/two"))
        #expect(await sidebar.locate(.favourite(try id(2, of: sidebar))) == (try inHome("link")))
        #expect(names(sidebar) == ["one", "two", "link"])
    }

    @Test("A favourite takes the new spelling of a folder whose name changed in case only")
    func respelled() async throws {
        let sidebar = try await sidebar()
        try move("home/one", to: "home/One")
        #expect(await sidebar.locate(.favourite(try id(0, of: sidebar))) == (try inHome("One")))
        try await expect(sidebar, ["One", "two"])
    }

    @Test("The root of a volume is a favourite with the name of the volume")
    func volumeRoot() async throws {
        let sidebar = try await sidebar()
        mounted.continuation.yield([.root: MountedVolume(name: "Macintosh HD")])
        try await observed({ self.names(sidebar, .locations) }, where: { !$0.isEmpty })
        await sidebar.addFavourite(Location(fileSystem: .local, path: .root))
        try await expect(sidebar, ["one", "two", "Macintosh HD"])
    }

    @Test("Favourites that cannot be read are left alone")
    func damaged() async throws {
        let file = store.appending(path: "favourites.json")
        try Data("damaged".utf8).write(to: file)
        let sidebar = SidebarModel(services: services())
        await sidebar.addFavourite(try inHome("one"))
        #expect(names(sidebar).isEmpty)
        #expect(!sidebar.canAddFavourite(try inHome("one")))
        #expect(try Data(contentsOf: file) == Data("damaged".utf8))
    }

    // MARK: - Opening

    @Test("An item opens in the active pane, in a new tab or in the other pane, and the focus goes to the active pane")
    func opening() async throws {
        try storeNoFavourites()
        let window = MainWindows(arguments: [], services: services()) { _ in }.window(UUID())
        var focusCount = 0
        window.model.onFocusFileView = { focusCount += 1 }
        await window.sidebar.addFavourite(try inHome("one"))
        await window.sidebar.addFavourite(try inHome("two"))
        try await expect(window.sidebar, ["one", "two"])
        let (one, two) = (try id(0, of: window.sidebar), try id(1, of: window.sidebar))
        let panes = window.model.panes

        await window.open(.favourite(one))
        #expect(panes.first.currentTab.location == (try inHome("one")))
        let visit = panes.first.currentTab.visit
        await window.open(.favourite(one))
        #expect(panes.first.currentTab.visit == visit, "It is there already")

        await window.open(.favourite(two), in: .otherPane)
        #expect(panes.second.currentTab.location == (try inHome("two")))
        #expect(window.model.activePane == .first)

        await window.open(.favourite(two), in: .newTab)
        #expect(panes.first.tabs.map(\.location) == [try inHome("one"), try inHome("two")])
        #expect(focusCount == 4)

        await window.open(.tag(0))
        #expect(focusCount == 4)
    }

    @Test("The favourite of the folder that the tab has ends its search and lists the folder")
    func openingDuringSearch() async throws {
        try storeNoFavourites()
        let files = InMemoryFileSystem(id: .local)
        try await files.createDirectory(VFSPath(components: [name("one")]))
        try await files.writeFile(VFSPath(components: [name("one"), name("file")]), Data())
        var services = services()
        services.fileSystem = { [files] in $0 == .local ? files : nil }
        let window = MainWindows(arguments: [], services: services) { _ in }.window(UUID())
        await window.sidebar.addFavourite(try inHome("one"))
        try await expect(window.sidebar, ["one"])
        let favourite = SidebarItem.ID.favourite(try id(0, of: window.sidebar))
        // The folder of the file system in memory has the path of the favourite's real folder.
        var parent = VFSPath.root
        for component in try inHome("one").path.components {
            parent = try parent.appending(component)
            try? await files.createDirectory(parent)
        }
        try await files.writeFile(parent.appending(name("file")), Data())
        await window.open(favourite)
        let tab = window.folders.first.tab
        try await observed({ window.folders.first.summary.state }, where: { $0 == .content })

        tab.search(for: "e")
        try await observed({ window.folders.first.summary.state }, where: { $0 == .noResults })
        let history = tab.history
        await window.open(favourite)
        #expect(tab.search == nil)
        #expect(tab.history == history)
        try await observed({ window.folders.first.summary.state }, where: { $0 == .content })
        #expect(tab.listing.rows.names == ["file"])
    }
}
