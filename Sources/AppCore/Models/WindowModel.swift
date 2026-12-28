import Foundation
import Observation

public typealias WindowID = UUID

/// One main window: two panes, which of them is active and how they are laid out (ui.md section 2.1).
@MainActor @Observable
public final class WindowModel {
    public let id: WindowID
    public let panes: (first: PaneModel, second: PaneModel)
    public var activePane = PaneSide.first
    public var layout = PaneLayout.sideBySide
    /// Asks whoever shows the window to close it, which it may refuse.
    @ObservationIgnored public var onCloseRequest: (() -> Void)?

    public init(id: WindowID = WindowID(), first: PaneModel, second: PaneModel) {
        self.id = id
        panes = (first, second)
    }

    public func pane(_ side: PaneSide) -> PaneModel {
        switch side {
        case .first: panes.first
        case .second: panes.second
        }
    }

    public var visiblePanes: [PaneSide] {
        layout == .single ? [activePane] : [.first, .second]
    }

    public func switchPane() {
        activePane = activePane.other
    }

    /// Closing a pane's only tab asks the window to close instead, and keeps the tab.
    public func closeTab(at index: Int, in side: PaneSide) {
        let pane = pane(side)
        if pane.tabs.count == 1 {
            onCloseRequest?()
        } else {
            _ = pane.removeTab(at: index)
        }
    }

    /// Does nothing for a pane's only tab. The active pane does not change.
    public func moveTabToOtherPane(at index: Int, from side: PaneSide) {
        let source = pane(side)
        guard source.tabs.count > 1 else { return }
        pane(side.other).addTab(source.removeTab(at: index))
    }
}
