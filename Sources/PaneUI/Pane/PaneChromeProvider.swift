import AppCore
import AppKit

/// The SwiftUI parts of a pane (ui.md section 17, decision 1). AppUI implements it, so that PaneUI stays AppKit-only.
@MainActor
public protocol PaneChromeProvider {
    /// Asked for every state. nil: no banner. `current`, the one that is there now, stays as it is when it is returned.
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController?
    /// Asked for every state. nil: the file view alone, as for content and refreshing.
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController?
    /// The bar above the file view while the tab is searched. Asked once per search bar that appears; the view follows
    /// the search itself. nil: no bar.
    func searchBar(in folder: PaneFolder) -> NSViewController?
    /// The content of the panel below the panes. Asked when the panel is first shown. nil: no panel.
    func bottomPanel(in window: MainWindow) -> NSViewController?
    /// The title of a command in the context menu. `hasTrash`: whether the folder has a Trash (Move to Trash or Delete…).
    func contextMenuTitle(for id: String, hasTrash: Bool) -> String
}

extension PaneChromeProvider {
    public func searchBar(in folder: PaneFolder) -> NSViewController? { nil }
    public func bottomPanel(in window: MainWindow) -> NSViewController? { nil }
    public func contextMenuTitle(for id: String, hasTrash: Bool) -> String { id }
}
