import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private let modes: [ViewMode] = [.list, .icons]

private func location(_ components: String...) -> Location {
    Location(fileSystem: .local, path: try! VFSPath(components: components.map(name)))
}

/// The designed states have an empty view, as those of the app. The others show the file list.
@MainActor private final class PlainChrome: PaneChromeProvider {
    private(set) var asked = 0

    func banner(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        asked += 1
        switch state {
        case .loading, .emptyFolder, .noResults, .accessNeeded, .error: break
        default: return nil
        }
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        return controller
    }
}

/// `MainWindows` on a `UserDefaults` suite of its own, and on a file system with /a (the folders b and empty, the files
/// x and y) and /c with a hundred files. A search finds a/x. A listing ends while the test waits, unless it holds them.
@MainActor private final class App {
    let files: ListingFileSystem
    let services: FolderServices
    private let suite = "cfm-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    let main: MainWindows
    var isHolding = false
    private var released = 0
    private var windows: [OffscreenWindow] = []

    init() async throws {
        let base = InMemoryFileSystem(id: .local)
        for folder in [["a"], ["a", "b"], ["a", "empty"], ["c"]] {
            try await base.createDirectory(VFSPath(components: folder.map(name)))
        }
        let many = (0..<100).map { ["c", String(format: "n%03d", $0)] }
        for file in [["a", "x"], ["a", "y"], ["a", "b", "inner"]] + many {
            try await base.writeFile(VFSPath(components: file.map(name)), Data())
        }
        let files = ListingFileSystem(base)
        self.files = files
        services = FolderServices(
            fileSystem: { $0 == .local ? files : nil },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in
                AsyncStream { events in
                    if let event = try? found(["a/x"]) { events.yield(event) }
                    events.finish()
                }
            })
        defaults = try #require(UserDefaults(suiteName: suite))
        main = MainWindows(arguments: [], services: services, defaults: defaults) { _ in }
    }

    /// As after a relaunch.
    func relaunched() throws -> MainWindows {
        let defaults = try #require(UserDefaults(suiteName: suite))
        return MainWindows(arguments: [], services: services, defaults: defaults) { _ in }
    }

    /// Lets every listing that has begun run to its end.
    func release() {
        while !isHolding, released < files.listCount {
            released += 1
            files.release(3, ofList: released)
        }
    }

    /// A window of `main` with its two panes, at /a and /c.
    func open(_ main: MainWindows? = nil) async -> TwoPanes {
        let panes = TwoPanes(self, (main ?? self.main).window(UUID()))
        windows.append(panes.offscreen)
        await panes.wait {
            panes.names(panes.first) == ["b", "empty", "x", "y"] && panes.names(panes.second).count == 100
        }
        panes.offscreen.makeFirstResponder(panes.first.fileViewController?.content)
        return panes
    }

    func close() {
        for window in windows { window.close() }
        defaults.removePersistentDomain(forName: suite)
    }
}

/// What a change of the setting has to leave alone.
private struct Kept: Equatable {
    let selected: [String]
    let top: String?
    let offset: CGFloat?
    let anchor: FileName?
    let status: String
}

/// Both panes of a window, side by side.
@MainActor private final class TwoPanes {
    private let app: App
    private let window: MainWindow
    let chrome = PlainChrome()
    let chromeClock = ManualClock()
    let first: PaneViewController
    let second: PaneViewController
    let offscreen: OffscreenWindow

    var model: WindowModel { window.model }
    var all: [PaneViewController] { [first, second] }
    var tab: TabModel { model.pane(.first).currentTab }

    init(_ app: App, _ window: MainWindow) {
        self.app = app
        self.window = window
        let tabs = (window.model.pane(.first).currentTab, window.model.pane(.second).currentTab)
        tabs.0.navigate(to: location("a"))
        tabs.1.navigate(to: location("c"))
        first = PaneViewController(folder: window.folders.first, chrome: chrome, clock: chromeClock)
        second = PaneViewController(folder: window.folders.second, chrome: chrome, clock: chromeClock)
        let both = NSSplitViewController()
        both.addSplitViewItem(NSSplitViewItem(viewController: first))
        both.addSplitViewItem(NSSplitViewItem(viewController: second))
        offscreen = OffscreenWindow(showing: both, size: NSSize(width: 900, height: 500))
    }

    // MARK: Waiting

    func wait(until condition: @MainActor () -> Bool, at place: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition was not met in time", sourceLocation: place)
                return
            }
            app.release()
            try? await Task.sleep(for: .milliseconds(1))
            offscreen.update()
        }
        await settle()
    }

    /// Time for the tasks that a change has started.
    func settle() async {
        for _ in 0..<5 {
            app.release()
            await updated()
            try? await Task.sleep(for: .milliseconds(1))
            offscreen.update()
        }
    }

    func perform(_ command: Command) async {
        model.perform(command)
        await settle()
    }

    /// The pane shows this folder of this pane's tab, in a view that has these rows.
    func go(
        _ pane: PaneViewController, to destination: Location, shows names: [String],
        at place: SourceLocation = #_sourceLocation
    ) async {
        folder(pane).navigate(to: destination)
        await wait(until: { self.names(pane) == names }, at: place)
    }

    // MARK: Rows

    func folder(_ pane: PaneViewController) -> TabModel {
        model.pane(pane === first ? .first : .second).currentTab
    }

    func view(_ pane: PaneViewController) -> FileViewController { pane.fileViewController as! FileViewController }

    func names(_ pane: PaneViewController) -> [String] {
        (pane.fileViewController as? FileViewController)?.dataSource.rows.names.map(\.display) ?? []
    }

    /// In the view, which must have the same as the tab.
    func selected(_ pane: PaneViewController) -> [String] {
        let view = view(pane)
        let names = view.content.shownSelectedRows.map { view.dataSource.entry(at: $0).name }
        #expect(Set(names) == folder(pane).selection.names)
        return names.map(\.display)
    }

    func rowCount(_ pane: PaneViewController) -> Int {
        switch view(pane).content {
        case let table as NSTableView: table.numberOfRows
        case let grid as IconGrid: grid.numberOfItems(inSection: 0)
        default: -1
        }
    }

    /// What the first row of the view says.
    func firstRow(_ pane: PaneViewController) -> String? {
        guard rowCount(pane) > 0 else { return nil }
        return switch view(pane).content {
        case let table as NSTableView:
            (table.view(
                atColumn: table.column(withIdentifier: ColumnSpec.Field.name.identifier), row: 0,
                makeIfNecessary: true) as? ListCellView)?.content?.text
        case let grid as IconGrid: grid.iconItem(at: 0)?.icon.content?.name
        default: nil
        }
    }

    func expectRow(_ pane: PaneViewController, _ isShown: Bool, at place: SourceLocation = #_sourceLocation) {
        offscreen.update()
        #expect(rowCount(pane) == names(pane).count + (isShown ? 1 : 0), sourceLocation: place)
        // An item that is scrolled away has no view in the grid.
        if view(pane).content is NSTableView || view(pane).topRows().isEmpty {
            #expect((firstRow(pane) == "..") == isShown, sourceLocation: place)
        }
    }

    func kept(_ pane: PaneViewController) -> Kept {
        let top = view(pane).topRows().first
        return Kept(
            selected: selected(pane), top: top?.name.display, offset: top?.offset.rounded(),
            anchor: folder(pane).scrollAnchor, status: pane.statusBar.label.stringValue)
    }

    // MARK: The state view

    var stateView: NSView? { first.stateViewController?.view }

    /// From the top of the area of the file view, which is not flipped.
    var stateTop: CGFloat? { stateView.map { first.container.bounds.maxY - $0.frame.maxY } }

    /// The lower edge of the first row, from the top of the area, as the view has its rows.
    var rowEdge: CGFloat {
        let content = view(first).content
        return first.container.bounds.maxY - content.convert(content.frame(ofRow: 0), to: first.container).minY
    }

    /// The state view fills the first pane's area from `top` down.
    func expectState(from top: CGFloat, at place: SourceLocation = #_sourceLocation) {
        offscreen.update()
        offscreen.update()
        guard let stateView, let stateTop else {
            Issue.record("There is no state view", sourceLocation: place)
            return
        }
        #expect(abs(stateTop - top) < 0.5, "\(stateTop) is not \(top)", sourceLocation: place)
        #expect(stateView.frame.minY == 0, sourceLocation: place)
        #expect(stateView.frame.width == first.container.bounds.width, sourceLocation: place)
    }

    func expectStateBelowRow(at place: SourceLocation = #_sourceLocation) {
        expectRow(first, true, at: place)
        #expect(view(first).topRows().isEmpty, "The list is at its top", sourceLocation: place)
        #expect(rowEdge > 10, sourceLocation: place)
        expectState(from: rowEdge, at: place)
        // The row takes clicks, and the state view those below it.
        #expect(hit(belowTop: rowEdge - 3)?.isDescendant(of: view(first).view) == true, sourceLocation: place)
        if let stateView {
            #expect(hit(belowTop: rowEdge + 3)?.isDescendant(of: stateView) == true, sourceLocation: place)
        }
    }

    /// What a click finds, over the first row's name and this far below the top of the area.
    private func hit(belowTop y: CGFloat) -> NSView? {
        let content = view(first).content
        let x = content.convert(content.frame(ofRow: 0), to: first.container).minX + 40
        let inWindow = first.container.convert(NSPoint(x: x, y: first.container.bounds.maxY - y), to: nil)
        let root = offscreen.contentView!
        return root.hitTest(root.superview?.convert(inWindow, from: nil) ?? inWindow)
    }

    // MARK: Keys and clicks

    func press(_ key: TestKey) {
        for pane in all { (pane.fileViewController as? FileViewController)?.modifierFlags = { [] } }
        offscreen.sendEvent(key.event(in: offscreen))
        offscreen.update()
    }

    /// Straight to the view, as after the window has found it.
    func doubleClickRow() {
        let view = view(first)
        view.modifierFlags = { [] }
        let frame = view.content.frame(ofRow: 0)
        let point = view.content.convert(NSPoint(x: frame.minX + 40, y: frame.midY), to: nil)
        view.content.mouseDown(with: mouse(.leftMouseDown, at: point, in: offscreen, clicks: 2))
    }
}

extension Unit_App_ParentRow {
    @Test(
        "The command shows the row in both panes of every window and takes it away, which lists nothing and keeps selections and scroll positions"
    )
    func commandInEveryPane() async throws {
        let app = try await App()
        defer { app.close() }
        let windows = [await app.open(), await app.open()]
        for panes in windows {
            panes.tab.selection = Selection(names: [name("x")], anchor: name("x"))
            panes.folder(panes.second).selection = Selection(names: [name("n052")], anchor: name("n052"))
            await panes.settle()
            let list = panes.view(panes.second)
            let clip = list.scrollView.contentView
            let row = list.content.frame(ofRow: 50).minY - clip.contentInsets.top + 5
            clip.scroll(to: NSPoint(x: 0, y: row))
            list.scrollView.reflectScrolledClipView(clip)
            await panes.settle()
        }
        let panes = windows.flatMap { window in window.all.map { (window, $0) } }
        let before = panes.map { $0.0.kept($0.1) }
        #expect(before[0].selected == ["x"])
        #expect(before[1].selected == ["n052"] && before[1].top == "n050" && before[1].anchor == name("n050"))
        let listed = app.files.listCount

        for (window, pane) in panes { window.expectRow(pane, false) }
        await windows[0].perform(.showParentFolderRow)
        for (window, pane) in panes {
            await window.settle()
            window.expectRow(pane, true)
        }
        #expect(panes.map { $0.0.kept($0.1) } == before)
        #expect(app.files.listCount == listed)

        // The command of another window is the same one.
        await windows[1].perform(.showParentFolderRow)
        for (window, pane) in panes {
            await window.settle()
            window.expectRow(pane, false)
        }
        #expect(panes.map { $0.0.kept($0.1) } == before)
        #expect(app.files.listCount == listed)

        // The counter does count.
        await windows[0].perform(.reload)
        await windows[0].wait { app.files.listCount == listed + 1 }
    }

    @Test("A new MainWindows on the same defaults shows the row in its panes")
    func relaunch() async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        await panes.perform(.showParentFolderRow)
        let next = await app.open(try app.relaunched())
        for pane in next.all { next.expectRow(pane, true) }
    }

    @Test(
        "In an empty folder and with a filter that matches nothing the state view begins below the row, which takes clicks and keys",
        arguments: modes)
    func emptyStates(mode: ViewMode) async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        panes.tab.viewMode = mode
        await panes.settle()

        /// The folder with the state view, and where up leads from there.
        let cases: [(shown: Location, filter: String?, above: Location)] = [
            (location("a", "empty"), nil, location("a")), (location("a"), "zzz", location()),
        ]
        for (shown, filter, above) in cases {
            func show() async {
                if panes.tab.location != shown { panes.tab.navigate(to: shown) }
                panes.tab.filter = filter
                await panes.wait {
                    panes.tab.location == shown && panes.stateView != nil && panes.names(panes.first).isEmpty
                        && panes.rowCount(panes.first) == (panes.model.settings.showsParentFolderRow ? 1 : 0)
                }
            }
            // As before the row.
            panes.model.settings.showsParentFolderRow = false
            await show()
            panes.expectRow(panes.first, false)
            panes.expectState(from: 0)
            let stateView = panes.stateView
            let asked = panes.chrome.asked

            await panes.perform(.showParentFolderRow)
            panes.expectStateBelowRow()
            #expect(panes.stateView === stateView)
            #expect(panes.offscreen.firstResponder === panes.view(panes.first).content)

            // The row has another height with each of these.
            var edges = [panes.rowEdge]
            let changes: [() -> Void] = [
                { panes.model.density = .compact }, { panes.model.listTextSize = 18 },
                { panes.model.iconSize = 128 },
            ]
            for change in changes {
                change()
                await panes.settle()
                panes.expectStateBelowRow()
                edges.append(panes.rowEdge)
            }
            #expect(edges[2] != edges[1], "The text size has changed the row")
            if mode == .list { #expect(edges[1] != edges[0]) } else { #expect(edges[3] != edges[2]) }
            panes.model.density = .regular
            panes.model.listTextSize = 13
            panes.model.iconSize = 64
            await panes.settle()

            await panes.perform(.showParentFolderRow)
            panes.expectState(from: 0)
            await panes.perform(.showParentFolderRow)
            panes.expectStateBelowRow()
            #expect(panes.chrome.asked == asked)

            panes.press(.up)
            panes.press(.return)
            await panes.wait { panes.tab.location == above && !panes.names(panes.first).isEmpty }
            await show()
            panes.expectStateBelowRow()
            panes.doubleClickRow()
            await panes.wait { panes.tab.location == above && !panes.names(panes.first).isEmpty }
        }
    }

    @Test("The loading view begins below the row, and without the row below the header of the list", arguments: modes)
    func loadingState(mode: ViewMode) async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        panes.tab.viewMode = mode
        await panes.settle()
        for hasRow in [false, true] {
            app.isHolding = false
            await panes.go(panes.first, to: location("a"), shows: ["b", "empty", "x", "y"])
            panes.model.settings.showsParentFolderRow = hasRow
            await panes.settle()
            app.isHolding = true
            panes.tab.navigate(to: location("a", "b"))
            await panes.wait { panes.chromeClock.sleeperCount == 1 && panes.names(panes.first).isEmpty }
            panes.chromeClock.advance(by: PaneViewController.loadingDelay)
            await panes.wait { panes.stateView != nil }
            let header = (panes.view(panes.first).content as? NSTableView)?.headerView?.frame.height ?? 0
            #expect((header > 0) == (mode == .list))
            if hasRow {
                #expect(panes.rowEdge > header + 10)
                panes.expectStateBelowRow()
                await panes.perform(.showParentFolderRow)
                panes.expectState(from: header)
                await panes.perform(.showParentFolderRow)
                panes.expectStateBelowRow()
            } else {
                panes.expectState(from: header)
            }
        }
    }

    @Test(
        "Rows that were kept under a state view, as after a failed refresh, do not hide the row; without it they stay",
        arguments: modes, [false, true])
    func keptRows(mode: ViewMode, isRowFirst: Bool) async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        panes.tab.viewMode = mode
        await panes.go(panes.first, to: location("c"), shows: (0..<100).map { String(format: "n%03d", $0) })
        panes.model.settings.showsParentFolderRow = isRowFirst
        await panes.settle()
        let list = panes.view(panes.first)
        list.content.scrollToRow(80)
        await panes.settle()
        let anchor = try #require(panes.tab.scrollAnchor)

        app.isHolding = true
        let listed = app.files.listCount
        await panes.perform(.reload)
        await panes.wait { app.files.listCount == listed + 1 }
        app.files.fail(VFSError.permissionDenied(path("c")), list: listed + 1)
        await panes.wait { panes.stateView != nil }
        #expect(panes.names(panes.first).count == 100)
        if !isRowFirst {
            panes.expectState(from: 0)
            #expect(panes.tab.scrollAnchor == anchor)
            await panes.perform(.showParentFolderRow)
        }
        panes.expectStateBelowRow()
    }

    @Test(
        "No row at the root, in results of Subfolders and of a tag, or in columns; it is back afterwards, and stays in This Folder and as icons"
    )
    func whereThePaneHasIt() async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        let pane = panes.first
        let folder = ["b", "empty", "x", "y"]
        await panes.perform(.showParentFolderRow)

        func expect(_ names: [String], row: Bool, at place: SourceLocation = #_sourceLocation) async {
            await panes.wait(until: { panes.names(pane) == names }, at: place)
            panes.expectRow(pane, row, at: place)
        }
        await expect(folder, row: true)
        panes.tab.search(for: "x")
        await expect(["x"], row: false)
        panes.tab.endSearch()
        await expect(folder, row: true)
        panes.tab.search(for: "x")
        await expect(["x"], row: false)
        panes.tab.setSearchScope(.thisFolder)
        await expect(["x"], row: true)
        #expect(panes.tab.search?.scope == .thisFolder)
        panes.tab.endSearch()
        await expect(folder, row: true)
        panes.tab.showItems(taggedWith: "Red")
        await expect(["x"], row: false)
        panes.tab.endSearch()
        await expect(folder, row: true)

        panes.tab.viewMode = .icons
        await panes.wait { pane.fileViewController is IconViewController }
        await expect(folder, row: true)
        panes.tab.viewMode = .columns
        await panes.wait {
            (pane.fileViewController as? ColumnViewController)?.columns.last?.list.dataSource.rows.names.count == 4
        }
        let columns = try #require(pane.fileViewController as? ColumnViewController).columns
        for column in columns {
            #expect(!column.list.dataSource.hasParentRow)
            #expect(column.list.table.numberOfRows == column.list.dataSource.rows.order.count)
        }
        panes.tab.viewMode = .list
        await panes.wait { pane.fileViewController is ListViewController }
        await expect(folder, row: true)

        await panes.go(pane, to: location(), shows: ["a", "c"])
        panes.expectRow(pane, false)
        await panes.go(pane, to: location("a"), shows: folder)
        panes.expectRow(pane, true)
    }

    @Test("Going up through the row selects the folder that was left in the view, and Back returns", arguments: modes)
    func goingUpInPane(mode: ViewMode) async throws {
        let app = try await App()
        defer { app.close() }
        let panes = await app.open()
        panes.tab.viewMode = mode
        await panes.perform(.showParentFolderRow)
        await panes.go(panes.first, to: location("a", "b"), shows: ["inner"])
        #expect(panes.offscreen.firstResponder === panes.view(panes.first).content)

        for byMouse in [false, true] {
            if byMouse {
                panes.doubleClickRow()
            } else {
                panes.press(.down)
                panes.press(.up)
                panes.press(.return)
            }
            await panes.wait { panes.names(panes.first) == ["b", "empty", "x", "y"] }
            #expect(panes.tab.location == location("a"))
            #expect(panes.selected(panes.first) == ["b"])

            await panes.perform(.back)
            await panes.wait { panes.names(panes.first) == ["inner"] }
            #expect(panes.tab.location == location("a", "b"))
            panes.expectRow(panes.first, true)
        }
    }
}
