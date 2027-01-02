import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// /a with one and two, /a/b, /c with three, and /home.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_Restoration {
    private let files = InMemoryFileSystem(id: .local)
    private let suite = "cfm-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() async throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        for folder in [["a"], ["a", "b"], ["c"], ["home"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["a", "one"], ["a", "two"], ["c", "three"]] {
            try await files.writeFile(VFSPath(components: file.map(name)), Data())
        }
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func windows(_ arguments: [String] = [], _ system: FolderServices? = nil) throws -> MainWindows {
        MainWindows(
            arguments: arguments, services: try system ?? testServices(files, home: location("home").path),
            defaults: defaults
        ) { _ in }
    }

    private func model(_ first: Location, _ second: Location, id: WindowID = WindowID()) -> WindowModel {
        WindowModel(
            id: id, first: PaneModel(tab: TabModel(location: first)), second: PaneModel(tab: TabModel(location: second))
        )
    }

    private func stored(_ id: WindowID) -> WindowSnapshot? { WindowStore(defaults).snapshot(of: id) }

    /// A window that is stored, as if the app had quit with it.
    private func store(_ window: WindowModel) {
        let store = WindowStore(defaults)
        store.opened(window)
        store.appWillQuit()
    }

    // MARK: - The snapshot

    /// The window after a relaunch.
    private func relaunched(_ window: WindowModel) throws -> WindowModel {
        store(window)
        return try windows().window(window.id).model
    }

    @Test("Everything of the window comes back")
    func window() throws {
        let window = model(try location("a"), try location("c"))
        window.frame = "10 20 900 600 0 0 1710 1073 "
        window.layout = .stacked
        window.activePane = .second
        window.paneSplit = 0.3
        window.density = .compact
        window.listTextSize = 15
        window.iconSize = 96
        window.showsTabBar = true
        window.showsHiddenFiles = true
        window.sidebarVisible = false
        window.inspectorVisible = true
        window.panes.first.addTab(TabModel(location: try location("home")))
        window.panes.first.addTab(TabModel(location: try location("a", "b")))
        window.panes.first.selectTab(at: 1)

        let again = try relaunched(window)
        #expect(again !== window)
        #expect(again.id == window.id)
        #expect(again.frame == window.frame)
        #expect(again.layout == .stacked)
        #expect(again.activePane == .second)
        #expect(again.paneSplit == 0.3)
        #expect(again.density == .compact)
        #expect(again.listTextSize == 15)
        #expect(again.iconSize == 96)
        #expect(again.showsTabBar)
        #expect(again.showsHiddenFiles)
        #expect(again.panes.first.tabs.allSatisfy { $0.listing.arrangement.showsHiddenFiles })
        #expect(!again.sidebarVisible)
        #expect(again.inspectorVisible)
        #expect(again.panes.first.tabs.map(\.location) == window.panes.first.tabs.map(\.location))
        #expect(again.panes.first.selectedTab == 1)
        #expect(again.panes.second.tabs.map(\.location) == [try location("c")])
        #expect(WindowSnapshot(again) == WindowSnapshot(window))
    }

    @Test("The bottom panel comes back, and a snapshot of a version without it still opens")
    func bottomPanel() throws {
        let window = model(try location("a"), try location("c"))
        window.bottomPanel = BottomPanelState(tab: .transfers, height: 321)
        #expect(try relaunched(window).bottomPanel == window.bottomPanel)

        let data = try JSONEncoder().encode(WindowSnapshot(window))
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "bottomPanel") != nil)
        let id = UUID()
        defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: "window.\(id.uuidString)")
        let again = try windows().window(id).model
        #expect(again.panes.first.currentTab.location == (try location("a")))
        #expect(again.bottomPanel == BottomPanelState())
    }

    @Test("Everything of a tab comes back but the filter, and folders first, which is a setting")
    func tab() throws {
        let window = model(try location("a"), try location("c"))
        let tab = window.panes.first.currentTab
        tab.selection.select(name("one"))
        tab.scrollAnchor = name("two")
        tab.navigate(to: try location("c"))
        tab.navigate(to: try location("a", "b"))
        tab.goBack()
        tab.viewMode = .list
        tab.sort = SortDescriptor(key: .size, ascending: false)
        tab.foldersFirst = false
        tab.columns = [
            ColumnSpec(.name, width: 200), ColumnSpec(.owner), ColumnSpec(.backendSpecific("x")),
        ]
        // A name that is no UTF-8.
        let raw = FileName(raw: Data([0xFF, 0x41]))
        tab.selection = Selection(names: [raw, name("three")], anchor: raw)
        tab.scrollAnchor = raw
        tab.filter = "x"

        let again = try relaunched(window).panes.first.currentTab
        #expect(again.location == (try location("c")))
        #expect(again.selection == tab.selection)
        #expect(again.scrollAnchor == raw)
        #expect(again.sort == tab.sort)
        #expect(again.listing.arrangement.sort == tab.sort)
        // This one is a setting for every tab, which is on here.
        #expect(again.foldersFirst)
        #expect(again.listing.arrangement.foldersFirst)
        #expect(again.columns == tab.columns)
        #expect(again.filter == nil)
        #expect(again.history == tab.history)
        again.goBack()
        #expect(again.location == (try location("a")))
        #expect(again.selection.names == [name("one")])
        #expect(again.scrollAnchor == name("two"))
    }

    @Test("At most 20 folders of each direction and 1,000 selected names are kept, the nearest folders first")
    func limits() throws {
        let window = model(try location("0"), try location("c"))
        let tab = window.panes.first.currentTab
        for number in 1...55 { tab.navigate(to: try location("\(number)")) }
        for _ in 0..<25 { tab.goBack() }
        tab.selection.names = Set((0..<1_500).map { name("file \($0)") })
        let again = try relaunched(window).panes.first.currentTab
        #expect(again.location == (try location("30")))
        #expect(again.history.back.count == 20)
        #expect(again.history.back.last?.location == (try location("29")))
        #expect(again.history.forward.count == 20)
        #expect(again.history.forward.last?.location == (try location("31")))
        #expect(again.selection.names.count == 1_000)
        #expect(again.selection.names.isSubset(of: tab.selection.names))

        tab.selection.names = [name("one"), name("two")]
        tab.navigate(to: try location("a"))
        tab.selection.names = Set((0..<999).map { name("file \($0)") })
        let other = try relaunched(window).panes.first.currentTab
        #expect(other.selection == tab.selection)
        #expect(other.history.back.last?.selection.names.count == 1, "Together no more than 1,000")
    }

    @Test("What cannot be read is removed, and other settings are left alone", arguments: ["{}", "x", nil])
    func damaged(text: String?) throws {
        let id = UUID()
        var data = Data((text ?? "").utf8)
        if text == nil {
            var snapshot = WindowSnapshot(model(try location("a"), try location("c")))
            snapshot.first.tabs = []
            data = try JSONEncoder().encode(snapshot)
        }
        defaults.set(data, forKey: "window.\(id.uuidString)")
        defaults.set("x", forKey: "window.other")
        let windows = try windows()
        #expect(windows.otherWindows().isEmpty)
        #expect(defaults.data(forKey: "window.\(id.uuidString)") == nil)
        #expect(defaults.string(forKey: "window.other") == "x")
        #expect(windows.window(id).model.panes.first.currentTab.location == (try location("home")))
    }

    // MARK: - Writing

    @Test("A change is written a second later, with all that has changed by then")
    func writing() async throws {
        let clock = ManualClock()
        let store = WindowStore(defaults, clock: clock)
        let window = model(try location("a"), try location("c"))
        store.opened(window)
        #expect(stored(window.id)?.layout == .sideBySide, "At once when the window opens")

        window.layout = .stacked
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(900))
        window.panes.second.currentTab.navigate(to: try location("a", "b"))
        #expect(stored(window.id)?.layout == .sideBySide)
        clock.advance(by: .milliseconds(100))
        try await waitUntil { [suite, id = window.id] in
            UserDefaults(suiteName: suite)?.data(forKey: "window.\(id.uuidString)")
                .flatMap(WindowSnapshot.init)?.layout == .stacked
        }
        #expect(stored(window.id)?.second.tabs[0].current.location == (try location("a", "b")))

        window.paneSplit = 0.2
        await clock.waitForSleeper()
    }

    @Test("Closing a window removes its snapshot, also when a change was still to be written")
    func closing() async throws {
        let clock = ManualClock()
        let store = WindowStore(defaults, clock: clock)
        let window = model(try location("a"), try location("c"))
        store.opened(window)
        window.layout = .stacked
        await clock.waitForSleeper()
        store.closed(window.id)
        #expect(stored(window.id) == nil)
        clock.advance(by: .seconds(1))
        for _ in 0..<20 { await Task.yield() }
        #expect(stored(window.id) == nil)
    }

    @Test("The window that was used last opens last, in front of the others")
    func order() throws {
        let store = WindowStore(defaults)
        let windows = try (0..<4).map { _ in model(try location("a"), try location("c")) }
        for window in windows {
            store.opened(window)
            store.becameKey(window.id)
        }
        store.becameKey(windows[0].id)
        store.closed(windows[2].id)
        store.appWillQuit()
        store.becameKey(windows[1].id)
        #expect(WindowStore(defaults).storedWindows() == [windows[1].id, windows[3].id, windows[0].id])
    }

    @Test("Quitting writes the last changes at once and keeps the snapshots of the windows that it closes")
    func quitting() throws {
        let windows = try windows()
        let window = windows.window(windows.nextWindow())
        window.didOpen()
        window.model.layout = .single
        windows.appWillQuit()
        window.model.activePane = .second
        window.willClose()
        #expect(stored(window.model.id)?.layout == .single)
        #expect(stored(window.model.id)?.activePane == .first)
    }

    // MARK: - Opening

    @Test("Each stored window opens once: the first in place of the window at launch, the others beside it")
    func opening() throws {
        let ids = [UUID(), UUID(), UUID()]
        for id in ids { store(model(try location("a"), try location("c"), id: id)) }
        let windows = try windows()
        let first = windows.nextWindow()
        #expect(windows.nextWindow() == first, "Until it is open")
        let shown = windows.window(first)
        let others = windows.otherWindows()
        #expect(Set([first] + others) == Set(ids))
        #expect(others.count == 2)
        #expect(windows.otherWindows().isEmpty)
        #expect(!ids.contains(windows.nextWindow()), "A later window is a new one")
        #expect(windows.window(first) === shown)
        for id in ids {
            #expect(windows.window(id).model.panes.first.currentTab.location == (try location("a")))
        }
    }

    @Test("Folders in the launch arguments open one window and leave the stored ones alone")
    func launchArguments() throws {
        let old = UUID()
        store(model(try location("a"), try location("c"), id: old))
        let windows = try windows(["-leftFolder", "/a/b"])
        let window = windows.window(windows.nextWindow())
        #expect(window.model.id != old)
        #expect(windows.otherWindows().isEmpty)
        #expect(window.model.panes.first.currentTab.location == (try location("a", "b")))
        window.didOpen()
        windows.appWillQuit()
        #expect(stored(window.model.id) == nil)
        #expect(stored(old) != nil)
    }

    // MARK: - The folders

    @Test("Only the visible tabs are looked for and listed, and another one when it is shown")
    func visibleTabs() async throws {
        let window = model(try location("a"), try location("c"))
        window.panes.first.addTab(TabModel(location: try location("a", "b")))
        window.layout = .single
        store(window)

        let files = ListingFileSystem(self.files)
        for list in 1...3 { files.release(3, ofList: list) }
        let again = try windows([], testServices(files, home: location("home").path)).window(window.id)
        try await observed({ again.folders.first.summary.state }, where: { $0 == .emptyFolder })
        #expect(files.listCount == 1)
        #expect(again.model.panes.first.tabs[0].isUnchecked)
        #expect(again.model.panes.second.currentTab.isUnchecked)

        again.model.panes.first.selectTab(at: 0)
        try await observed({ again.folders.first.summary.state }, where: { $0 == .content })
        #expect(files.listCount == 2)
        #expect(!again.model.panes.first.tabs[0].isUnchecked)
        #expect(again.model.panes.second.currentTab.isUnchecked)
    }

    /// Where the first tab of a window that was at `location` is after a relaunch, and what it says.
    private func place(
        _ location: Location, _ services: FolderServices,
        where isMet: @escaping (Location) -> Bool
    ) async throws -> (Location, PaneNote?) {
        let window = model(location, location)
        window.layout = .single
        store(window)
        let folder = try windows([], services).window(window.id).folders.first
        try await observed({ folder.tab.location }, where: isMet)
        try await observed({ folder.summary.state }, where: { [.content, .emptyFolder].contains($0) })
        return (folder.tab.location, folder.summary.note)
    }

    @Test("A tab whose folder is gone opens the nearest folder above it that exists")
    func goneFolder() async throws {
        let services = testServices(files, home: try location("home").path)
        let (place, note) = try await place(location("a", "b", "x", "y"), services) {
            $0 != (try? location("a", "b", "x", "y"))
        }
        #expect(place == (try location("a", "b")))
        #expect(note == .folderGone(name: "y"))
    }

    @Test("A tab on a volume that is not mounted opens the home folder", arguments: ["Volumes", "volumes"])
    func goneVolume(folder: String) async throws {
        try await files.createDirectory(location(folder).path)
        let services = testServices(files, home: try location("home").path)
        let (place, note) = try await place(location(folder, "Share", "x"), services) {
            $0 != (try? location(folder, "Share", "x"))
        }
        #expect(place == (try location("home")))
        #expect(note == .volumeGone(name: "Share"))
    }

    @Test("A folder is gone also when a file has taken the place of one above it")
    func fileInPath() async throws {
        let services = testServices(files, home: try location("home").path)
        let old = try location("a", "one", "x")
        let (place, note) = try await place(old, services) { $0 != old }
        #expect(place == (try location("a")))
        #expect(note == .folderGone(name: "x"))
    }

    @Test("A folder that was moved while the app was closed is found by its bookmark")
    func movedFolder() async throws {
        let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporary) }
        let root = URL(filePath: String(cString: temporary)).appending(path: suite)
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["old/folder", "new"] {
            try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        let old = Location(fileSystem: .local, path: try DiskFileSystem.path(root.path + "/old/folder"))
        var services = testServices(LocalFS())
        services.findFolder = { await FoundFolder.find($0, bookmark: $1) }

        // The bookmark is made when the folder has been listed.
        let first = try windows([], services).window(UUID())
        let tab = first.model.panes.first.currentTab
        tab.navigate(to: old)
        #expect(tab.bookmark == nil)
        try await observed({ tab.bookmark }, where: { $0 != nil })

        // As it was at the end of the last run, with a folder to go forward to.
        tab.navigate(to: try location("home"))
        tab.goBack()
        tab.selection.select(name("file"))
        tab.scrollAnchor = name("file")
        try await observed({ tab.bookmark }, where: { $0 != nil })
        try FileManager.default.moveItem(at: root.appending(path: "old/folder"), to: root.appending(path: "new/name"))
        first.model.layout = .single
        store(first.model)
        let second = try windows([], services).window(first.model.id)
        let again = second.model.panes.first.currentTab
        try await observed({ again.location }, where: { $0 != old })
        try await observed({ second.folders.first.summary.state }, where: { [.content, .emptyFolder].contains($0) })
        #expect(again.location.path.typed == root.path + "/new/name")
        #expect(second.folders.first.summary.note == nil)
        #expect(again.selection.names == [name("file")])
        #expect(again.scrollAnchor == name("file"))
        #expect(again.history.forward.map(\.location) == [try location("home")])
        #expect(again.history.back.count == 1)
    }
}
