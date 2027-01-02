import AppCore
import AppKit
import Foundation
import Observation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private func location(_ components: String...) -> Location {
    Location(fileSystem: .local, path: try! VFSPath(components: components.map(name)))
}

private func file(_ text: String) -> Entry {
    Entry(name: name(text), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
}

private func files(_ count: Int) -> [Entry] {
    (0..<count).map { file(String(format: "m%03d", $0)) }
}

/// Records what the pane asks for and answers with an empty view controller, unless told not to.
@MainActor private final class RecordingChrome: PaneChromeProvider {
    private(set) var states: [PaneState] = []
    private(set) var stateViews: [NSViewController] = []
    var hasStateViews = true
    var bannerView: (() -> NSViewController)?
    private(set) var banner: NSViewController?
    private let asked = AsyncStream.makeStream(of: PaneState.self)

    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? {
        banner = bannerView?()
        return banner
    }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        states.append(state)
        asked.continuation.yield(state)
        guard hasStateViews else { return nil }
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        stateViews.append(controller)
        return controller
    }

    /// Returns when this state has been asked for. Every request is returned once, in order.
    func waitUntilAsked(for state: PaneState) async {
        for await next in asked.stream where next == state { return }
    }
}

/// The first pane of a window at /a, with the files x and y, in an off-screen window. There are also /a/b, /c with w,
/// /empty, /home, /locked, which privacy protection blocks, and /broken. Every listing waits for the test, and the two
/// clocks move only when the test says so.
@MainActor private final class Pane {
    let files: ListingFileSystem
    let chrome = RecordingChrome()
    let chromeClock = ManualClock()
    let folderClock = ManualClock()
    let model: WindowModel
    let services: FolderServices
    var folder: PaneFolder
    var controller: PaneViewController!
    let window: OffscreenWindow

    var tab: TabModel { folder.tab }
    var list: ListViewController { controller.fileViewController as! ListViewController }

    init(batches: [[Entry]]? = nil, chrome prepare: (RecordingChrome) -> Void = { _ in }) async throws {
        let base = InMemoryFileSystem(id: .local)
        for folder in [["a"], ["a", "b"], ["c"], ["empty"], ["home"], ["locked"], ["broken"]] {
            try await base.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["a", "x"], ["a", "y"], ["c", "w"]] {
            try await base.writeFile(VFSPath(components: file.map(name)), Data(count: 1))
        }
        let files = ListingFileSystem(base, batches: batches)
        self.files = files
        services = FolderServices(
            fileSystem: { $0 == .local ? files : nil },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: {
                AsyncStream {
                    $0.yield([.root: MountedVolume(name: "Disk")])
                    $0.finish()
                }
            },
            isPrivacyDenial: { $0 == path("locked") },
            homeFolder: path("home"))
        model = WindowModel(
            first: PaneModel(tab: Self.tab("a")), second: PaneModel(tab: Self.tab("c")))
        folder = PaneFolder(window: model, side: .first, services: services, clock: folderClock)
        prepare(chrome)
        controller = PaneViewController(folder: folder, chrome: chrome, clock: chromeClock)
        window = OffscreenWindow(showing: controller)
    }

    static func tab(_ components: String...) -> TabModel {
        TabModel(location: Location(fileSystem: .local, path: try! VFSPath(components: components.map(name))))
    }

    /// Lets the listing with this number run to its end.
    func finish(_ list: Int = 1) {
        files.release(3, ofList: list)
    }

    func load() async {
        await files.waitUntilAsked(forBatch: 1)
        finish()
        await chrome.waitUntilAsked(for: .content)
        window.update()
    }

    func navigate(_ components: String...) {
        tab.navigate(
            to: Location(fileSystem: .local, path: try! VFSPath(components: components.map(name))))
    }

    /// The list views that are anywhere in the window.
    var tables: [NSTableView] {
        OffscreenWindow.tables(in: controller.view).filter { $0.accessibilityIdentifier() == "pane.list" }
    }

    var listControllers: [ListViewController] {
        controller.children.compactMap { $0 as? ListViewController }
    }

    /// The last view that the provider returned, which has to be in the slot.
    var stateViewInSlot: NSViewController? {
        guard let view = chrome.stateViews.last, controller.stateViewController === view,
            view.parent === controller, view.view.superview === controller.container
        else { return nil }
        return view
    }

    var status: String { controller.statusBar.label.stringValue }
}

@MainActor private func isGone(_ controller: NSViewController?) -> Bool {
    controller?.parent == nil && controller?.view.superview == nil
}

/// Keeps a click to itself, as the hosting view of a SwiftUI view does.
private final class DeafView: NSView {
    private(set) var clicks = 0

    /// The window of a test is never key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { clicks += 1 }
}

/// Sends the application a click in the middle of `rect`, as the window server would. Only in an exit test, in a run loop
/// of its own, as for table rows.
@MainActor private func click(_ view: NSView, in rect: NSRect? = nil, of window: OffscreenWindow) {
    window.update()
    let rect = rect ?? view.bounds
    let point = view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    let (down, up) = (mouse(.leftMouseDown, at: point, in: window), mouse(.leftMouseUp, at: point, in: window))
    click(following: [up]) { NSApplication.shared.sendEvent(down) }
}

@MainActor private func clickingEverywhere() async -> Never {
    do {
        let pane = try await Pane { $0.hasStateViews = false }
        await pane.load()
        let (controller, window, table) = (pane.controller!, pane.window, pane.list.table)
        window.makeFirstResponder(table)

        func check(
            _ view: NSView, in rect: NSRect? = nil, activates: Bool = true,
            at location: SourceLocation = #_sourceLocation
        ) {
            pane.model.activePane = .second
            click(view, in: rect, of: window)
            #expect(pane.model.activePane == (activates ? .first : .second), sourceLocation: location)
        }
        // The file view keeps the focus while the other pane is the active one.
        check(table, in: table.rect(ofRow: 1))
        #expect(window.firstResponder === table)
        check(try #require(table.headerView))
        check(controller.statusBar.label)
        check(controller.statusBar)
        check(controller.pathBar.view)

        let cover = DeafView(frame: controller.container.bounds)
        controller.container.addSubview(cover)
        check(cover)
        #expect(cover.clicks == 1, "The view gets the click too")
        // What lies over the pane is not in it, and a hidden pane is not clicked.
        cover.removeFromSuperview()
        window.contentView = NSView(frame: controller.view.frame)
        window.contentView?.addSubview(controller.view)
        window.contentView?.addSubview(cover)
        check(cover, activates: false)
        cover.removeFromSuperview()
        controller.view.isHidden = true
        check(controller.statusBar, activates: false)
        window.close()
    } catch {
        Issue.record(error)
    }
    exit(finished)
}

extension Unit_App_PaneChrome {
    /// One after another: some tests post the app's own notifications, which every pane hears.
    @MainActor @Suite(.serialized)
    struct PaneControllerTests {
        // MARK: Layout

        @Test("The parts are stacked, each across the pane, and hidden parts take no space")
        func layout() async throws {
            let banner = NSViewController()
            banner.view = NSView()
            banner.view.translatesAutoresizingMaskIntoConstraints = false
            banner.view.heightAnchor.constraint(equalToConstant: 40).isActive = true
            let pane = try await Pane { $0.bannerView = { banner } }
            defer { pane.window.close() }
            await pane.load()
            let controller = pane.controller!

            func frames(_ parts: [NSView]) -> [NSRect] {
                parts.map { $0.convert($0.bounds, to: controller.view) }
            }
            var parts = [controller.pathBar.view, banner.view, controller.container, controller.statusBar]
            #expect(controller.tabStrip.isHidden)
            #expect(
                frames(parts) == [
                    NSRect(x: 0, y: 470, width: 700, height: 30), NSRect(x: 0, y: 430, width: 700, height: 40),
                    NSRect(x: 0, y: 22, width: 700, height: 408), NSRect(x: 0, y: 0, width: 700, height: 22),
                ])
            #expect(banner.parent === controller)
            #expect(pane.list.view.frame == controller.container.bounds)
            #expect(pane.stateViewInSlot?.view.frame == controller.container.bounds)

            pane.chrome.bannerView = nil
            pane.model.showsTabBar = true
            pane.tab.filter = "nothing"
            await pane.chrome.waitUntilAsked(for: .noResults)
            pane.window.update()
            parts.remove(at: 1)
            #expect(isGone(banner))
            #expect(
                frames([controller.tabStrip] + parts) == [
                    NSRect(x: 0, y: 472, width: 700, height: 28), NSRect(x: 0, y: 442, width: 700, height: 30),
                    NSRect(x: 0, y: 22, width: 700, height: 388), NSRect(x: 0, y: 0, width: 700, height: 22),
                ])
            // A filter has its bar between the path bar and the file view.
            #expect(frames([controller.filterBar]) == [NSRect(x: 0, y: 410, width: 700, height: 32)])

            // The parts follow the width of the pane, also the tab strip, which has been taken out and put back.
            for width: CGFloat in [320, 900] {
                pane.window.setContentSize(NSSize(width: width, height: 500))
                pane.window.update()
                #expect(frames([controller.tabStrip] + parts).map(\.width) == [width, width, width, width])
            }
        }

        // MARK: States

        @Test("Each state that can occur locally asks for its view, which is in the slot and then gone")
        func states() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            var previous: NSViewController?

            func check(_ state: PaneState, _ status: String, at location: SourceLocation = #_sourceLocation) async {
                await pane.chrome.waitUntilAsked(for: state)
                let view = pane.stateViewInSlot
                #expect(view != nil, sourceLocation: location)
                #expect(isGone(previous), sourceLocation: location)
                #expect(pane.status == status, sourceLocation: location)
                previous = view
            }
            await pane.files.waitUntilAsked(forBatch: 1)
            await pane.chromeClock.waitForSleeper()
            pane.chromeClock.advance(by: .milliseconds(150))
            await check(.loading, "Loading…")
            // Below the header of the list, under which the skeleton rows belong.
            pane.window.update()
            let header = try #require(pane.list.table.headerView).frame.height
            #expect(header > 0)
            #expect(previous?.view.frame.maxY == pane.controller.container.bounds.maxY - header)

            pane.finish()
            await check(.content, "3 items")
            #expect(previous?.view.frame == pane.controller.container.bounds)

            pane.tab.listing.refresh()
            await check(.refreshing, "Updating…")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
            pane.finish(2)
            await check(.content, "3 items")

            pane.tab.filter = "nothing"
            await check(.noResults, "0 results")
            pane.tab.filter = nil
            await check(.content, "3 items")

            pane.navigate("empty")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 3)
            pane.finish(3)
            await check(.emptyFolder, "0 items")

            pane.navigate("locked")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 4)
            pane.files.fail(VFSError.permissionDenied(path("locked")), list: 4)
            await check(.accessNeeded, "Access not granted")

            pane.navigate("broken")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 5)
            pane.files.fail(VFSError.permissionDenied(path("broken")), list: 5)
            await check(.error(.permissionDenied(path("broken"))), "Permission denied")

            pane.navigate("c")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 6)
            pane.finish(6)
            await check(.content, "1 item")
        }

        @Test("A provider that returns nil leaves the file view alone")
        func noStateView() async throws {
            let pane = try await Pane { $0.hasStateViews = false }
            defer { pane.window.close() }
            await pane.load()
            #expect(pane.controller.stateViewController == nil)
            #expect(pane.controller.container.subviews == [pane.list.view])
            #expect(pane.controller.children.count == 2)
        }

        @Test("An empty folder keeps its view during a refresh")
        func refreshingEmptyFolder() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            pane.navigate("empty")
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
            pane.finish(2)
            await pane.chrome.waitUntilAsked(for: .emptyFolder)
            let view = try #require(pane.stateViewInSlot)
            let requests = pane.chrome.states.count

            pane.tab.listing.refresh()
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 3)
            await updated()
            #expect(pane.status == "Updating…")
            #expect(pane.chrome.states.count == requests)
            #expect(pane.stateViewInSlot === view)
            pane.finish(3)
            for await summary in Observations({ [folder = pane.folder] in folder.summary })
            where summary.state == .emptyFolder { break }
            await updated()
            #expect(pane.status == "0 items")
            #expect(pane.chrome.states.count == requests)
            #expect(pane.stateViewInSlot === view)

            // Another tab does not keep it, although its folder is as empty.
            pane.folder.pane.addTab(Pane.tab("empty"))
            await updated()
            #expect(isGone(view))
        }

        @Test("The status bar counts a folder that is being read, and more items are no other state")
        func loadingMore() async throws {
            let pane = try await Pane(batches: [files(3), [file("z")]])
            defer { pane.window.close() }
            await pane.files.waitUntilAsked(forBatch: 1)
            pane.files.release()
            await pane.chrome.waitUntilAsked(for: .loadingMore(count: 3))
            #expect(pane.status == "Loading… 3 items so far")
            pane.files.release(2)
            await pane.chrome.waitUntilAsked(for: .content)
            #expect(pane.status == "4 items")
            #expect(pane.chrome.states == [.loadingMore(count: 3), .content])
        }

        @Test("The loading view is asked for only when the folder takes 150 ms")
        func loadingDelay() async throws {
            let slow = try await Pane()
            defer { slow.window.close() }
            await slow.chromeClock.waitForSleeper()
            slow.chromeClock.advance(by: .milliseconds(149))
            await updated()
            #expect(slow.chrome.states.isEmpty)
            #expect(slow.controller.stateViewController == nil)
            slow.chromeClock.advance(by: .milliseconds(1))
            await slow.chrome.waitUntilAsked(for: .loading)

            let fast = try await Pane()
            defer { fast.window.close() }
            await fast.chromeClock.waitForSleeper()
            await fast.load()
            fast.chromeClock.advance(by: .seconds(1))
            await updated()
            #expect(fast.chrome.states == [.content])

            // And the old view goes at once, not after the 150 ms.
            fast.navigate("c")
            await fast.chromeClock.waitForSleeper()
            #expect(fast.controller.stateViewController == nil)
        }

        // MARK: File view

        @Test("There is one file view controller and one table, whatever tab and view mode")
        func oneFileView() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            var seen: [(scroll: NSScrollView, document: NSView)] = []

            func check(at location: SourceLocation = #_sourceLocation) async {
                await updated()
                #expect(pane.listControllers.count == 1, sourceLocation: location)
                #expect(pane.tables.count == 1, sourceLocation: location)
                #expect(pane.list.tab === pane.tab, sourceLocation: location)
                #expect(pane.list.view.superview === pane.controller.container, sourceLocation: location)
                if !seen.contains(where: { $0.scroll === pane.list.scrollView }) {
                    seen.append((pane.list.scrollView, pane.list.table))
                }
                #expect(seen.allSatisfy { $0.scroll.documentView === $0.document }, sourceLocation: location)
            }
            await check()
            weak let first = pane.controller.fileViewController
            pane.window.makeFirstResponder(pane.list.table)

            pane.folder.pane.addTab(Pane.tab("c"))
            await check()
            #expect(pane.window.firstResponder === pane.list.table, "The keyboard stays with the file view")
            pane.tab.viewMode = .icons
            await updated()
            let icons = try #require(pane.controller.fileViewController as? IconViewController)
            #expect(pane.tables.isEmpty)
            #expect(pane.controller.container.subviews == [icons.view])
            #expect(pane.window.firstResponder === icons.grid)
            pane.tab.viewMode = .columns
            await updated()
            let columns = try #require(pane.controller.fileViewController as? ColumnViewController)
            #expect(pane.tables.isEmpty)
            #expect(pane.controller.container.subviews == [columns.view])
            #expect(pane.window.firstResponder === columns.table, "And with the column of the folder")
            pane.tab.viewMode = .list
            await check()
            #expect(pane.window.firstResponder === pane.list.table)
            pane.folder.pane.selectTab(at: 0)
            await check()
            pane.folder.pane.selectTab(at: 1)
            await check()
            pane.model.closeTab(at: 1, in: .first)
            await check()
            #expect(seen.count == 6)
            #expect(first == nil)
        }

        @Test("A tab that comes back has its selection and its top row again")
        func stateOfTab() async throws {
            let pane = try await Pane(batches: [files(100)])
            defer { pane.window.close() }
            await pane.load()
            pane.list.table.selectRowIndexes([60], byExtendingSelection: false)
            pane.list.table.scrollRowToVisible(99)
            await updated()
            let anchor = try #require(pane.tab.scrollAnchor)

            pane.folder.pane.addTab(Pane.tab("c"))
            await updated()
            pane.folder.pane.selectTab(at: 0)
            await pane.chrome.waitUntilAsked(for: .content)
            await updated()
            pane.window.update()
            #expect(pane.list.table.selectedRowIndexes == [60])
            #expect(pane.tab.scrollAnchor == anchor)
            let top = pane.list.scrollView.contentView.bounds.minY + pane.list.scrollView.contentView.contentInsets.top
            #expect(pane.list.table.row(at: NSPoint(x: 1, y: top + 1)) > 50)
        }

        // MARK: Wiring

        @Test("The first crumb is the name of the root volume, and the app's activity reaches the folder")
        func wiring() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            await updated()
            #expect(pane.controller.pathBar.pathControl.pathItems.map(\.title) == ["Disk", "a"])
            // The process of a test is never active.
            #expect(!pane.folder.isAppActive)
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            #expect(pane.folder.isAppActive)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            #expect(!pane.folder.isAppActive)

            // Another file system is not on that volume.
            pane.tab.navigate(to: Location(fileSystem: .connection(ConnectionID()), path: path("a")))
            await updated()
            #expect(pane.controller.pathBar.pathControl.pathItems.map(\.title) == ["/", "a"])
        }

        @Test("Only its own window becoming key refreshes an old listing")
        func keyWindow() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            await updated()
            pane.folderClock.advance(by: .seconds(6))
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: NSWindow())
            await updated()
            #expect(pane.files.listCount == 1)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: pane.window)
            await pane.files.waitUntilAsked(forBatch: 1, ofList: 2)
        }

        // MARK: Active pane and focus

        @Test("The file view as first responder makes the pane active")
        func activePane() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            pane.model.activePane = .second
            pane.window.makeFirstResponder(nil)
            #expect(pane.model.activePane == .second)
            pane.window.makeFirstResponder(pane.list.table)
            #expect(pane.model.activePane == .first)
        }

        @Test("Every click in the pane makes it active, also one that a view keeps to itself")
        func clicks() async {
            await #expect(processExitsWith: .exitCode(finished)) {
                await clickingEverywhere()
            }
        }

        @Test("Go to Folder goes where the folder says, and gives the focus back after Return and Esc")
        func goToFolder() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            await pane.load()
            let field = pane.controller.pathBar.field

            func key(_ selector: Selector) throws {
                try #require(field.currentEditor() as? NSTextView).doCommand(by: selector)
            }
            pane.model.activePane = .second
            pane.controller.goToFolder()
            #expect(pane.model.activePane == .first)
            #expect(!field.isHidden)
            try key(#selector(NSResponder.cancelOperation))
            #expect(field.isHidden)
            #expect(pane.window.firstResponder === pane.list.table)

            pane.controller.goToFolder()
            try #require(field.currentEditor()).string = "~"
            try key(#selector(NSResponder.insertNewline))
            await pane.controller.pathBar.resolving?.value
            #expect(pane.tab.location == location("home"))
            #expect(field.isHidden)
            #expect(pane.window.firstResponder === pane.list.table)
        }

        // MARK: Accessibility and life

        @Test("The pane is a group with an identifier per side and a label of its own")
        func accessibility() async throws {
            let pane = try await Pane()
            defer { pane.window.close() }
            let second = PaneViewController(
                folder: PaneFolder(window: pane.model, side: .second, services: pane.services),
                chrome: pane.chrome)
            second.loadViewIfNeeded()
            let views = [pane.controller.view, second.view]
            #expect(views.map { $0.isAccessibilityElement() } == [true, true])
            #expect(views.map { $0.accessibilityRole() } == [.group, .group])
            #expect(views.map { $0.accessibilityIdentifier() } == ["pane.first", "pane.second"])
            let labels = views.compactMap { $0.accessibilityLabel() }
            #expect(Set(labels).count == 2)
            #expect(labels.allSatisfy { !$0.isEmpty && !$0.contains("pane.") })
        }

        @Test("The pane is released when its window closes")
        func released() async throws {
            let pane = try await Pane()
            await pane.load()
            pane.window.makeFirstResponder(pane.list.table)
            await updated()
            weak let controller = pane.controller
            weak let list = pane.controller.fileViewController
            pane.controller = nil
            pane.window.close()
            await updated()
            #expect(controller == nil)
            #expect(list == nil)
        }
    }
}
