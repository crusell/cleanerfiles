import AppCore
import AppKit

/// The SwiftUI parts of a pane (ui.md section 17, decision 1). AppUI implements it, so that PaneUI stays AppKit-only.
@MainActor
public protocol PaneChromeProvider {
    /// nil: no banner.
    func banner(for state: PaneState, in folder: PaneFolder) -> NSViewController?
    /// Asked for every state. nil: the file view alone, as for content and refreshing.
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController?
}
