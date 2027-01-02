import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_FocusRegions {
    private let window: WindowModel

    init() throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b"))))
        // As the views do.
        window.onFocusFileView = { [unowned window] in
            (window.sidebarHasFocus, window.inspectorHasFocus) = (false, false)
        }
        window.inspectorVisible = true
        window.bottomPanel.tab = .transfers
    }

    /// The region that has the focus after the command, and no other has it.
    private func move(_ command: Command) -> String {
        window.perform(command)
        let others = [
            window.sidebarHasFocus ? "sidebar" : nil, window.bottomPanelHasFocus ? "panel" : nil,
            window.inspectorHasFocus ? "inspector" : nil,
        ].compactMap(\.self)
        #expect(others.count < 2)
        return others.first ?? (window.activePane == .first ? "first" : "second")
    }

    @Test("The focus goes round the sidebar, both panes, the bottom panel and the inspector, and back")
    func all() {
        #expect(
            (1...6).map { _ in move(.focusNextRegion) } == [
                "second", "panel", "inspector", "sidebar", "first", "second",
            ])
        #expect(
            (1...6).map { _ in move(.focusPreviousRegion) } == [
                "first", "sidebar", "inspector", "panel", "second", "first",
            ])
    }

    @Test("Hidden regions are skipped")
    func hidden() {
        window.bottomPanel.tab = nil
        #expect((1...4).map { _ in move(.focusNextRegion) } == ["second", "inspector", "sidebar", "first"])
        window.sidebarVisible = false
        window.layout = .single
        #expect((1...2).map { _ in move(.focusNextRegion) } == ["inspector", "first"])
        window.hasRoomForInspector = false
        #expect(move(.focusNextRegion) == "first")
    }

    @Test("An inspector that is hidden while it has the focus gives it to the active pane", arguments: [true, false])
    func hiding(isUser: Bool) {
        window.inspectorHasFocus = true
        if isUser { window.inspectorVisible = false } else { window.hasRoomForInspector = false }
        #expect(!window.inspectorHasFocus)
        var count = 0
        window.onFocusFileView = { count += 1 }
        window.inspectorVisible.toggle()
        #expect(count == 0, "The focus was elsewhere")
    }
}
