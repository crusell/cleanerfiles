import AppCore
import AppKit
import InMemoryFS
import Testing
import VFS

@testable import PaneUI

extension NarrowPane {
    /// On a file system that is limited or not; only the capabilities say so.
    fileprivate convenience init(isLimited: Bool) {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.limited = isLimited
        self.init(capabilities: capabilities)
    }

    fileprivate var limited: PathIndicatorView { bar.limitedIndicator }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_LimitedIndicator {
    @Test("A limited file system shows Limited in the path bar, and the path ends before it")
    func shown() async throws {
        let pane = NarrowPane(isLimited: true)
        defer { pane.window.close() }
        try await eventually { !pane.limited.isHiddenOrHasHiddenAncestor }
        pane.expectShown(pane.limited, text: "Limited")
        #expect(pane.bar.indicator.isHidden)
    }

    @Test("Another file system shows nothing")
    func hidden() async throws {
        let pane = NarrowPane(isLimited: false)
        defer { pane.window.close() }
        try await eventually { pane.folder.tab.capabilities != nil }
        pane.window.update()
        #expect(pane.limited.isHiddenOrHasHiddenAncestor)
        #expect(pane.bar.pathControl.frame.maxX == NarrowPane.width - 8)
    }

    /// A navigation forgets the capabilities of the tab until the new folder has answered.
    @Test("It stays while the capabilities of the next folder are not known yet")
    func staysWhileUnknown() async throws {
        let pane = NarrowPane(isLimited: true)
        defer { pane.window.close() }
        try await eventually { !pane.limited.isHiddenOrHasHiddenAncestor }
        pane.folder.tab.capabilities = nil
        try await Task.sleep(for: .milliseconds(200))
        #expect(pane.folder.tab.capabilities == nil)
        pane.expectShown(pane.limited, text: "Limited")
    }

    @Test("VoiceOver reads it as one text, and the help tag explains it")
    func accessibility() async throws {
        let pane = NarrowPane(isLimited: true)
        defer { pane.window.close() }
        try await eventually { !pane.limited.isHiddenOrHasHiddenAncestor }
        let help =
            "This connection uses SCP, which lists folders through the server’s shell. Transfers can’t resume, and files are copied one at a time."
        #expect(pane.limited.isAccessibilityElement() && pane.limited.accessibilityRole() == .staticText)
        #expect(pane.limited.accessibilityLabel() == "Limited")
        #expect(pane.limited.toolTip == help && pane.limited.accessibilityHelp() == help)
        #expect(pane.limited.accessibilityIdentifier() == "pane.path.limited")
    }
}
