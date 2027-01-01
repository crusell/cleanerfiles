import AppCore
import AppKit
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// Gives the same controller for the bottom panel, or none.
@MainActor private final class PanelChrome: PaneChromeProvider {
    let panel: NSViewController?
    private(set) var asked = 0

    init(hasPanel: Bool = true) {
        if hasPanel {
            panel = NSViewController()
            panel?.view = NSView()
        } else {
            panel = nil
        }
    }

    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }

    func bottomPanel(in window: MainWindow) -> NSViewController? {
        asked += 1
        return panel
    }
}

/// A main window's content in a window of 1,001 by 700 points.
@MainActor private struct Content {
    let model: WindowModel
    let chrome: PanelChrome
    let controller: ContentSplitViewController
    let window: OffscreenWindow

    init(chrome: PanelChrome = PanelChrome(), panel: BottomPanelState? = nil) {
        let files = InMemoryFileSystem(id: .local)
        let main = MainWindows(arguments: [], services: quietServices(files)) { _ in }.window(UUID())
        if let panel { main.model.bottomPanel = panel }
        model = main.model
        self.chrome = chrome
        controller = ContentSplitViewController(window: main, chrome: chrome)
        controller.reducesMotion = { true }
        window = OffscreenWindow(
            showing: controller, size: NSSize(width: 1001, height: 700), styleMask: [.borderless, .resizable])
    }

    func settle() async {
        await updated()
        window.update()
    }

    /// Of the slot, 0 while it is collapsed or absent.
    var panelHeight: Double {
        let items = controller.splitViewItems
        guard items.count == 2, !items[1].isCollapsed else { return 0 }
        return items[1].viewController.view.frame.height
    }

    var paneHeight: Double { controller.paneArea.view.frame.height }

    var showsFakeController: Bool {
        chrome.panel?.view.window === window && chrome.panel.map { Double($0.view.frame.height) } == panelHeight
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_BottomPanel {
    @Test("The slot is made when first shown, at the height of the model, collapses and comes back at that height")
    func showAndHide() async {
        let content = Content()
        defer { content.window.close() }
        await content.settle()
        #expect(content.controller.splitViewItems.count == 1)
        #expect(content.chrome.asked == 0)

        content.model.perform(.showTransfers)
        await content.settle()
        #expect(content.panelHeight == BottomPanelState.defaultHeight)
        #expect(content.showsFakeController)
        #expect(content.paneHeight == 700 - 1 - BottomPanelState.defaultHeight)

        content.model.perform(.showTransfers)
        await content.settle()
        #expect(content.controller.splitViewItems[1].isCollapsed)
        #expect(content.paneHeight == 700)

        content.model.bottomPanel.height = 310
        content.model.perform(.showTransfers)
        await content.settle()
        #expect(content.panelHeight == 310)
        #expect(content.chrome.asked == 1)
    }

    @Test("A panel that was open is there from the start, and hiding it moves the focus to the active pane")
    func restored() async {
        let content = Content(panel: BottomPanelState(tab: .transfers, height: 200))
        defer { content.window.close() }
        await content.settle()
        #expect(content.panelHeight == 200)
        content.window.makeFirstResponder(nil)
        content.model.perform(.showTransfers)
        await content.settle()
        #expect(content.window.firstResponder === content.controller.paneArea.panes[0].fileViewController?.table)
    }

    @Test("The pane area takes the changes of the window height")
    func resize() async {
        let content = Content(panel: BottomPanelState(tab: .transfers, height: 200))
        defer { content.window.close() }
        for height in [900.0, 500, 700] {
            content.window.setContentSize(NSSize(width: 1001, height: height))
            await content.settle()
            #expect(content.panelHeight == 200)
            #expect(content.paneHeight == height - 1 - 200)
        }
        #expect(content.model.bottomPanel.height == 200)
    }

    @Test("A window too low for the height keeps it in the model and gives it back when it grows")
    func low() async {
        let content = Content(panel: BottomPanelState(tab: .transfers, height: 400))
        defer { content.window.close() }
        // The least height of a main window (design-spec.md section 2).
        content.window.setContentSize(NSSize(width: 1001, height: 480))
        await content.settle()
        #expect(content.paneHeight == 160)
        #expect(content.panelHeight == 480 - 1 - 160)
        #expect(content.model.bottomPanel.height == 400)
        content.window.setContentSize(NSSize(width: 1001, height: 700))
        await content.settle()
        #expect(content.panelHeight == 400)
    }

    @Test("Stacked panes keep their least heights in the lowest window with a tall panel")
    func stacked() async {
        let content = Content(panel: BottomPanelState(tab: .transfers, height: 400))
        defer { content.window.close() }
        content.model.perform(.setLayout(.stacked))
        await content.settle()
        content.window.setContentSize(NSSize(width: 1001, height: 480))
        await content.settle()
        #expect(content.paneHeight >= 321)
        #expect(content.panelHeight >= BottomPanelState.minimumHeight)
        content.window.setContentSize(NSSize(width: 1001, height: 900))
        await content.settle()
        #expect(content.panelHeight == 400)
    }

    @Test("With motion the slot ends up as without it")
    func animated() async throws {
        let content = Content()
        defer { content.window.close() }
        content.controller.reducesMotion = { false }
        await content.settle()
        for expected in [BottomPanelState.defaultHeight, 0, BottomPanelState.defaultHeight] {
            content.model.perform(.showTransfers)
            await content.settle()
            for _ in 0..<200 where content.panelHeight != expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(400))
            content.window.update()
            #expect(content.panelHeight == expected, "\(content.panelHeight) \(content.paneHeight) \(expected)")
        }
    }

    @Test("Dragging the divider writes the height; other resizing does not")
    func drag() async {
        let content = Content(panel: BottomPanelState(tab: .transfers, height: 200))
        defer { content.window.close() }
        await content.settle()
        content.controller.splitView.setPosition(400, ofDividerAt: 0)
        await content.settle()
        #expect(content.model.bottomPanel.height == 200)

        content.controller.isDragging = { true }
        content.controller.splitView.setPosition(450, ofDividerAt: 0)
        content.controller.isDragging = { false }
        await content.settle()
        #expect(content.model.bottomPanel.height == 700 - 1 - 450)
        #expect(content.panelHeight == 249)
    }

    @Test("Without a controller from the provider there is no slot")
    func noController() async {
        let content = Content(chrome: PanelChrome(hasPanel: false))
        defer { content.window.close() }
        content.model.perform(.showTransfers)
        await content.settle()
        #expect(content.controller.splitViewItems.count == 1)
        #expect(content.paneHeight == 700)
    }
}
