import AppCore
import SwiftUI

/// Gives the inspector the keyboard as a region of the window (ui.md section 3.3), and tells the window where it is.
struct InspectorFocus: ViewModifier {
    let window: WindowModel

    @FocusState private var hasFocus: Bool

    func body(content: Content) -> some View {
        content
            // So that it can have the keyboard also when nothing in it takes keys. Only for the command: a click on it
            // would take the keyboard from the files.
            .focusable(window.inspectorHasFocus)
            .focused($hasFocus)
            .onChange(of: window.inspectorHasFocus) { hasFocus = $1 }
            .onChange(of: hasFocus) { window.inspectorHasFocus = $1 }
    }
}
