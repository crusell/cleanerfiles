import AppCore
import AppKit
import InMemoryFS
import Testing
import VFS

@testable import PaneUI

/// Says nothing of its own: the pane is plain, and only the capabilities say that it is limited.
@MainActor private final class PlainChrome: PaneChromeProvider {
    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }
}

/// A pane on a file system that is limited or not, as narrow as a pane can be.
@MainActor private final class LimitedPane {
    static let width: CGFloat = 280
    let chrome = PlainChrome()
    let model: WindowModel
    let folder: PaneFolder
    let controller: PaneViewController
    let window: OffscreenWindow

    init(isLimited: Bool) {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.limited = isLimited
        let files = InMemoryFileSystem(id: .local, capabilities: capabilities)
        func tab() -> TabModel { TabModel(location: Location(fileSystem: .local, path: .root)) }
        model = WindowModel(first: PaneModel(tab: tab()), second: PaneModel(tab: tab()))
        folder = PaneFolder(window: model, side: .first, services: quietServices(files))
        controller = PaneViewController(folder: folder, chrome: chrome)
        window = OffscreenWindow(showing: controller, size: NSSize(width: Self.width, height: 400))
    }

    var bar: PathBarViewController { controller.pathBar }
    var indicator: PathIndicatorView { bar.limitedIndicator }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_LimitedIndicator {
    @Test("A limited file system shows Limited in the path bar, and the path ends before it")
    func shown() async throws {
        let pane = LimitedPane(isLimited: true)
        defer { pane.window.close() }
        try await eventually { !pane.indicator.isHiddenOrHasHiddenAncestor }
        pane.window.update()
        let frame = pane.indicator.convert(pane.indicator.bounds, to: pane.bar.view)
        #expect(pane.bar.view.bounds.contains(frame))
        #expect(frame.maxX == LimitedPane.width - 8)
        #expect(pane.indicator.label.stringValue == "Limited")
        #expect(pane.bar.pathControl.frame.width > 0 && pane.bar.pathControl.frame.maxX < frame.minX)
        #expect(pane.bar.indicator.isHidden)
    }

    @Test("Another file system shows nothing")
    func hidden() async throws {
        let pane = LimitedPane(isLimited: false)
        defer { pane.window.close() }
        try await eventually { pane.folder.tab.capabilities != nil }
        pane.window.update()
        #expect(pane.indicator.isHiddenOrHasHiddenAncestor)
        #expect(pane.bar.pathControl.frame.maxX == LimitedPane.width - 8)
    }

    @Test("VoiceOver reads it as one text, and the help tag explains it")
    func accessibility() async throws {
        let pane = LimitedPane(isLimited: true)
        defer { pane.window.close() }
        try await eventually { !pane.indicator.isHiddenOrHasHiddenAncestor }
        let help =
            "This connection uses SCP, which lists folders through the server’s shell. Transfers can’t resume, and files are copied one at a time."
        #expect(pane.indicator.isAccessibilityElement() && pane.indicator.accessibilityRole() == .staticText)
        #expect(pane.indicator.accessibilityLabel() == "Limited")
        #expect(pane.indicator.toolTip == help && pane.indicator.accessibilityHelp() == help)
        #expect(pane.indicator.accessibilityIdentifier() == "pane.path.limited")
    }
}
