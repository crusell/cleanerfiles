import AppCore
import AppKit
import Foundation
import QuickLookUI
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// The time limit of the suite ends it.
@MainActor private func wait(until condition: () -> Bool) async {
    while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
}

/// A window whose first pane shows /a with the files x, y and z. No test shows the panel itself.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_QuickLookItems {
    private let main: MainWindow
    private let content: ContentSplitViewController
    private let window: OffscreenWindow
    private var changes = 0
    private var model: WindowModel { main.model }
    private var tab: TabModel { model.panes.first.currentTab }
    private var pane: PaneViewController { content.paneArea.panes[0] }

    init() async throws {
        let files = InMemoryFileSystem(id: .local)
        try await files.createDirectory(path("a"))
        for file in ["x", "y", "z"] {
            try await files.writeFile(path("a", file), Data())
        }
        main = MainWindows(arguments: [], services: quietServices(files)) { _ in }.window(UUID())
        main.model.panes.first.currentTab.navigate(
            to: Location(fileSystem: .local, path: path("a")))
        content = ContentSplitViewController(window: main, chrome: NoChrome())
        window = OffscreenWindow(showing: content)
        let tab = main.model.panes.first.currentTab
        await wait { tab.listing.rows.order.count == 3 }
    }

    isolated deinit { window.close() }

    private func items() -> PreviewItems {
        PreviewItems(pane: pane) { [weak self] _, _ in self?.changes += 1 }
    }

    private func paths(_ items: PreviewItems) -> [String] {
        (0..<items.numberOfPreviewItems(in: nil)).compactMap {
            items.previewPanel(nil, previewItemAt: $0).previewItemURL?.path
        }
    }

    private func select(_ names: String...) {
        tab.selection = Selection(names: Set(names.map(name)))
    }

    @Test("There is one item for each selected entry, in the order of the list")
    func order() async throws {
        select("z", "x")
        let items = items()
        #expect(paths(items) == ["/a/x", "/a/z"])
        tab.sort.ascending = false
        await wait { self.paths(items) == ["/a/z", "/a/x"] }
    }

    @Test("An item keeps its place in the preview when the list is sorted again, and has none when it is gone")
    func place() {
        select("x", "z")
        let earlier = PreviewList(of: tab)
        select("x", "y", "z")
        #expect(PreviewList(of: tab).index(ofItem: 1, in: earlier) == 2)
        select("x", "y")
        #expect(PreviewList(of: tab).index(ofItem: 1, in: earlier) == nil)
    }

    @Test("Selected items that are still to come are waited for, and the folder stands for those that are gone")
    func notListed() async {
        select("gone")
        let items = items()
        #expect(paths(items) == ["/a"])
        tab.navigate(to: Location(fileSystem: .local, path: .root))
        select("a")
        #expect(PreviewList(of: tab).count == 0)
        await wait { self.paths(items) == ["/a"] && self.tab.listing.rows.order.count == 1 }
        select("gone")
        await wait { self.paths(items) == ["/"] }
    }

    @Test("With nothing selected there is one item, the folder")
    func folder() async throws {
        let items = items()
        #expect(paths(items) == ["/a"])
        tab.navigate(to: Location(fileSystem: .local, path: .root))
        await wait { self.paths(items) == ["/"] }
    }

    @Test("A change of the selection or of the tab updates the panel")
    func updates() async throws {
        select("x")
        let items = items()
        let before = changes
        select("y")
        await wait { self.paths(items) == ["/a/y"] }
        #expect(changes == before + 1)
        model.panes.first.addTab(TabModel(location: Location(fileSystem: .local, path: .root)))
        await wait { self.paths(items) == ["/"] }
    }

    @Test(
        "The arrow keys of the panel select the next item, those of Quick Look are taken, and the others are its own",
        arguments: fileViewModes)
    func keys(mode: ViewMode) async throws {
        tab.viewMode = mode
        await wait { self.pane.fileViewController is ColumnViewController == (mode == .columns) }
        select("x")
        let items = items()
        #expect(items.previewPanel(nil, handle: TestKey.down.event(in: window)))
        #expect(tab.selection.names == [name("y")])
        await wait { self.paths(items) == ["/a/y"] }
        #expect(items.previewPanel(nil, handle: TestKey.space.event(in: window)))
        #expect(items.previewPanel(nil, handle: TestKey.text("y").event(.command, in: window)))
        #expect(!items.previewPanel(nil, handle: TestKey.return.event(in: window)))
    }

    @Test("In icon view ← and → select the next item too, unless the panel has several to go through")
    func keysOfIcons() async throws {
        tab.viewMode = .icons
        await wait { self.pane.fileViewController is IconViewController }
        select("x")
        let items = items()
        #expect(items.previewPanel(nil, handle: TestKey.right.event(in: window)))
        #expect(tab.selection.names == [name("y")])
        await wait { self.paths(items) == ["/a/y"] }
        #expect(items.previewPanel(nil, handle: TestKey.left.event(in: window)))
        #expect(tab.selection.names == [name("x")])
        select("x", "y")
        await wait { self.paths(items).count == 2 }
        #expect(!items.previewPanel(nil, handle: TestKey.right.event(in: window)))
    }

    @Test("The pane with the focus is where the panel finds its controller")
    func responderChain() throws {
        window.makeFirstResponder(pane.fileViewController?.table)
        let focused: NSResponder = try #require(window.firstResponder)
        let accepts = #selector(NSObject.acceptsPreviewPanelControl)
        #expect(sequence(first: focused, next: \.nextResponder).first { $0.responds(to: accepts) } === pane)
    }

    @Test("Quick Look works on the Mac, not in an archive yet, and on a server only with an engine")
    func state() {
        #expect(model.state(of: .quickLook).isEnabled)
        tab.navigate(to: Location(fileSystem: .connection(UUID()), path: .root))
        #expect(model.state(of: .quickLook) == .disabled(.notAvailableYet))
        let archive = Location(fileSystem: .local, path: path("a", "x"))
        tab.navigate(to: Location(fileSystem: .archive(container: archive), path: .root))
        #expect(model.state(of: .quickLook) == .disabled(.notAvailableYet))
        #expect(PreviewList(of: tab).count == 0)
    }

    @Test("A space in a name that is being typed does not reach the menus, and any other does")
    func typedSpace() throws {
        let table = try #require(pane.fileViewController?.table)
        window.makeFirstResponder(table)
        #expect(!table.performKeyEquivalent(with: TestKey.space.event(at: 1, in: window)))
        table.keyDown(with: TestKey.text("x").event(at: 2, in: window))
        #expect(table.performKeyEquivalent(with: TestKey.space.event(at: 2.1, in: window)))
        #expect(!table.performKeyEquivalent(with: TestKey.space.event(at: 9, in: window)))
    }
}
