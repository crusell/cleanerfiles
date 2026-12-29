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
    public var density = Density.regular
    /// The tab strip then also shows for one tab.
    public var showsTabBar = false
    public static let listTextSizes = 10...18
    /// In points, always within `listTextSizes`.
    public var listTextSize: Int {
        get { textSize }
        set { textSize = min(max(newValue, Self.listTextSizes.lowerBound), Self.listTextSizes.upperBound) }
    }
    private var textSize = 13
    public var sidebarVisible = true
    /// The part of the pane area that the first pane has when both show, from 0 to 1.
    public var paneSplit = 0.5
    /// Set by whoever sees the first responder.
    public var keyFocus = KeyFocus.elsewhere
    /// Asks whoever shows the window to close it, which it may refuse.
    @ObservationIgnored public var onCloseRequest: (() -> Void)?
    /// Opens the selection of the active pane when it is not one folder.
    @ObservationIgnored var onOpen: (() -> Void)?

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

    /// Held by the listings of all tabs, which are not observable. Setting it changes every tab of the window.
    public var showsHiddenFiles: Bool {
        get {
            access(keyPath: \.showsHiddenFiles)
            return pane(activePane).currentTab.listing.arrangement.showsHiddenFiles
        }
        set {
            withMutation(keyPath: \.showsHiddenFiles) {
                for tab in panes.first.tabs + panes.second.tabs {
                    tab.listing.arrangement.showsHiddenFiles = newValue
                }
            }
        }
    }

    public func switchPane() {
        activePane = activePane.other
    }

    /// Closing a pane's only tab asks the window to close instead, and keeps the tab.
    public func closeTab(at index: Int, in side: PaneSide) {
        if pane(side).removeTab(at: index) == nil {
            onCloseRequest?()
        }
    }

    /// Does nothing for a pane's only tab. The active pane does not change.
    public func moveTabToOtherPane(at index: Int, from side: PaneSide) {
        guard let tab = pane(side).removeTab(at: index) else { return }
        pane(side.other).addTab(tab)
    }
}
