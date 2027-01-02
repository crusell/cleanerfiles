import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// The pane area of a window whose panes show an empty folder.
@MainActor private final class Area {
    let model: WindowModel
    let controller: PaneAreaViewController
    let window: OffscreenWindow

    init() {
        let files = InMemoryFileSystem(id: .local)
        let services = quietServices(files)
        func pane() -> PaneModel { PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: .root))) }
        let model = WindowModel(first: pane(), second: pane())
        self.model = model
        controller = PaneAreaViewController(
            model: model,
            folders: [PaneSide.first, .second].map { PaneFolder(window: model, side: $0, services: services) },
            chrome: NoChrome())
        window = OffscreenWindow(showing: controller, size: NSSize(width: 1001, height: 601))
        window.update()
    }

    var frames: [NSRect] { controller.panes.map(\.view.frame) }
    var visible: [Bool] { controller.splitViewItems.map { !$0.isCollapsed } }

    func settle() async {
        await updated()
        window.update()
    }
}

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PaneArea {
    @Test("The panes share the width equally, and keep their shares when the window is resized")
    func shares() async {
        let area = Area()
        defer { area.window.close() }
        #expect(area.frames.map(\.width) == [500, 500])
        area.model.paneSplit = 0.4
        await area.settle()
        #expect(area.frames.map(\.width) == [400, 600])
        area.window.setContentSize(NSSize(width: 1501, height: 601))
        area.window.update()
        #expect(area.frames.map(\.width) == [600, 900])
        #expect(area.model.paneSplit == 0.4)
    }

    @Test("The window keeps the share that the user gives a pane by dragging the divider")
    func drag() async {
        let area = Area()
        defer { area.window.close() }
        area.controller.isDragging = { true }
        area.controller.splitView.setPosition(600, ofDividerAt: 0)
        area.window.update()
        #expect(area.model.paneSplit == 0.6)
        await area.settle()
        #expect(area.frames.map(\.width) == [600, 400])
    }

    @Test("A pane is at least 280 points wide")
    func minimum() async {
        let area = Area()
        defer { area.window.close() }
        area.model.paneSplit = 0
        await area.settle()
        #expect(area.frames[0].width == 280)
    }

    @Test("Stacked puts the first pane above the second")
    func stacked() async {
        let area = Area()
        defer { area.window.close() }
        area.model.perform(.setLayout(.stacked))
        await area.settle()
        #expect(area.frames.map(\.width) == [1001, 1001])
        #expect(area.frames.map(\.height) == [300, 300])
        #expect(area.controller.panes[0].view.convert(NSPoint.zero, to: nil).y > 300)
        area.model.perform(.setLayout(.sideBySide))
        await area.settle()
        #expect(area.frames.map(\.width) == [500, 500])
    }

    @Test("Single shows the active pane alone, and the keyboard follows it")
    func single() async {
        let area = Area()
        defer { area.window.close() }
        area.controller.focusActivePane()
        area.model.perform(.setLayout(.single))
        await area.settle()
        #expect(area.visible == [true, false])
        #expect(area.frames[0].width == 1001)
        area.model.perform(.switchPane)
        await area.settle()
        #expect(area.visible == [false, true])
        #expect(area.window.firstResponder === area.controller.panes[1].fileViewController?.table)
        #expect(area.model.activePane == .second)
        area.model.perform(.setLayout(.sideBySide))
        await area.settle()
        #expect(area.visible == [true, true])
        #expect(area.frames.map(\.width) == [500, 500])
    }

    @Test("The window model moves the focus to the active pane and to its path bar")
    func focusRequests() throws {
        let files = InMemoryFileSystem(id: .local)
        let window = MainWindows(arguments: [], services: quietServices(files)) { _ in }.window(UUID())
        let controller = ContentSplitViewController(window: window, chrome: NoChrome())
        let offscreen = OffscreenWindow(showing: controller)
        defer { offscreen.close() }
        offscreen.makeFirstResponder(nil)
        window.model.perform(.focusNextRegion)
        #expect(window.model.activePane == .second)
        #expect(offscreen.firstResponder === controller.paneArea.panes[1].fileViewController?.table)
        window.model.perform(.goToFolder)
        #expect(window.model.keyFocus == .text)
        #expect((offscreen.firstResponder as? NSView)?.isDescendant(of: controller.paneArea.panes[1].view) == true)
    }

    @Test("The window goes back to its place, tells the model of a new one, and is forgotten when it closes")
    func restoredFrame() throws {
        let suite = "cfm-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let files = InMemoryFileSystem(id: .local)
        let window = MainWindows(arguments: [], services: quietServices(files), defaults: defaults) { _ in }
            .window(UUID())
        let key = "window.\(window.model.id.uuidString)"
        let model = NSWindow(
            contentRect: NSRect(x: 60, y: 70, width: 900, height: 500), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.model.frame = model.frameDescriptor
        let offscreen = OffscreenWindow(
            showing: ContentSplitViewController(window: window, chrome: NoChrome()),
            styleMask: [.borderless, .resizable])
        #expect(offscreen.frame.size == model.frame.size)
        #expect(defaults.data(forKey: key) != nil)
        offscreen.setContentSize(NSSize(width: 800, height: 450))
        #expect(window.model.frame == offscreen.frameDescriptor)
        offscreen.close()
        #expect(defaults.data(forKey: key) == nil)
    }

    @Test("The window knows whether its keys go to a file view, to text or elsewhere")
    func keyFocus() async {
        let area = Area()
        defer { area.window.close() }
        area.window.makeFirstResponder(nil)
        #expect(area.model.keyFocus == .elsewhere)
        area.controller.focusActivePane()
        #expect(area.model.keyFocus == .fileView)
        area.controller.panes[0].goToFolder()
        #expect(area.model.keyFocus == .text)
        area.window.makeFirstResponder(nil)
        #expect(area.model.keyFocus == .elsewhere)
        // As the terminal does: its keys must not act on files.
        let terminal = TextClient()
        area.window.contentView?.addSubview(terminal)
        area.window.makeFirstResponder(terminal)
        #expect(area.model.keyFocus == .text)
    }
}

/// Takes text, but is no `NSText`.
private final class TextClient: NSView, @MainActor NSTextInputClient {
    override var acceptsFirstResponder: Bool { true }
    func insertText(_ string: Any, replacementRange: NSRange) {}
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange() }
    func markedRange() -> NSRange { NSRange() }
    func hasMarkedText() -> Bool { false }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { .zero }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}
