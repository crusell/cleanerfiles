import AppCore
import AppKit
import InMemoryFS
import Observation
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// Says what the test says, as a coordinator does that is observed.
@MainActor @Observable private final class ToldChrome: PaneChromeProvider {
    var isPlain: Bool

    init(_ isPlain: Bool) { self.isPlain = isPlain }

    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { isPlain }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }
}

/// A pane that is as narrow as a pane can be.
@MainActor private final class NarrowPane {
    static let width: CGFloat = 280
    let chrome: ToldChrome
    let model: WindowModel
    let folder: PaneFolder
    let controller: PaneViewController
    let window: OffscreenWindow

    init(isPlain: Bool, at path: VFSPath = .root) {
        chrome = ToldChrome(isPlain)
        func tab() -> TabModel { TabModel(location: Location(fileSystem: .local, path: path)) }
        model = WindowModel(first: PaneModel(tab: tab()), second: PaneModel(tab: tab()))
        folder = PaneFolder(window: model, side: .first, services: quietServices(InMemoryFileSystem(id: .local)))
        controller = PaneViewController(folder: folder, chrome: chrome)
        window = OffscreenWindow(showing: controller, size: NSSize(width: Self.width, height: 400))
    }

    var bar: PathBarViewController { controller.pathBar }
    var indicator: PathIndicatorView { bar.indicator }

    /// The whole indicator can be seen, at the trailing edge, and the path and the field end before it.
    func expectShown(sourceLocation: SourceLocation = #_sourceLocation) {
        window.update()
        // In the bar's coordinates: the indicator sits in a stack with the one of legacy SCP.
        let frame = indicator.convert(indicator.bounds, to: bar.view)
        #expect(!indicator.isHiddenOrHasHiddenAncestor, sourceLocation: sourceLocation)
        #expect(bar.view.bounds.width == Self.width && bar.view.bounds.contains(frame), sourceLocation: sourceLocation)
        #expect(frame.maxX == Self.width - 8, sourceLocation: sourceLocation)
        #expect(indicator.label.stringValue == "Not encrypted", sourceLocation: sourceLocation)
        #expect(
            indicator.label.frame.width >= indicator.label.intrinsicContentSize.width, sourceLocation: sourceLocation)
        #expect(indicator.symbol.image != nil && indicator.symbol.frame.width > 0, sourceLocation: sourceLocation)
        for control in [bar.pathControl, bar.field] {
            #expect(control.frame.width > 0 && control.frame.maxX < frame.minX, sourceLocation: sourceLocation)
        }
    }
}

@MainActor private func clickingTheIndicator() async -> Never {
    let pane = NarrowPane(isPlain: true)
    pane.window.update()
    let indicator = pane.indicator
    let point = indicator.convert(NSPoint(x: indicator.bounds.midX, y: indicator.bounds.midY), to: nil)
    let hit = pane.window.contentView?.hitTest(point)
    #expect(hit?.isDescendant(of: indicator) == true)
    let down = mouse(.leftMouseDown, at: point, in: pane.window)
    let up = mouse(.leftMouseUp, at: point, in: pane.window)
    click(following: [up]) { hit?.mouseDown(with: down) }
    await updated()
    pane.expectShown()
    pane.window.close()
    exit(finished)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_UnencryptedWarning_Indicator {
    @Test("The indicator is there when the provider says so, and follows a change")
    func follows() async throws {
        let pane = NarrowPane(isPlain: false)
        defer { pane.window.close() }
        pane.window.update()
        #expect(pane.indicator.isHidden)
        #expect(pane.bar.pathControl.frame.maxX == NarrowPane.width - 8)
        pane.chrome.isPlain = true
        try await eventually { !pane.indicator.isHidden }
        pane.expectShown()
        pane.chrome.isPlain = false
        try await eventually { pane.indicator.isHidden }
        pane.window.update()
        #expect(pane.bar.pathControl.frame.maxX == NarrowPane.width - 8)
    }

    @Test("It stays beside a very long path, and while Go to Folder is open")
    func longPath() async throws {
        let names = (1...40).map { name("a folder with a long name \($0)") }
        let pane = NarrowPane(isPlain: true, at: try VFSPath(components: names))
        defer { pane.window.close() }
        pane.expectShown()
        pane.controller.goToFolder()
        #expect(!pane.bar.field.isHidden)
        pane.expectShown()
    }

    @Test("It has no action, no menu and nothing that closes it")
    func isNoControl() {
        let pane = NarrowPane(isPlain: true)
        defer { pane.window.close() }
        func check(_ view: NSView) {
            #expect(!(view is NSButton) && (view as? NSControl)?.action == nil)
            #expect(view.menu == nil)
            view.subviews.forEach(check)
        }
        check(pane.indicator)
        #expect(pane.indicator.gestureRecognizers.isEmpty)
        #expect(pane.indicator.accessibilityCustomActions()?.isEmpty ?? true)
    }

    @Test("A click leaves it there")
    func click() async {
        await #expect(processExitsWith: .exitCode(finished)) { await clickingTheIndicator() }
    }

    @Test("VoiceOver reads it as one text, and the help tag says what it means")
    func accessibility() {
        let pane = NarrowPane(isPlain: true)
        defer { pane.window.close() }
        let help = "Passwords and files of this connection travel unencrypted."
        #expect(pane.indicator.isAccessibilityElement() && pane.indicator.accessibilityRole() == .staticText)
        #expect(pane.indicator.accessibilityLabel() == "Not encrypted")
        #expect(pane.indicator.toolTip == help && pane.indicator.accessibilityHelp() == help)
    }
}
