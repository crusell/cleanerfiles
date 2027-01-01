import SwiftUI

/// The title of a sheet, or of one of its steps. All of it is in the help tag when it is cut.
struct SheetHeading: View {
    private let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(verbatim: title).font(.headline).lineLimit(4).truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true).help(title)
            .accessibilityLabel(title).accessibilityAddTraits(.isHeader)
    }
}

extension View {
    /// Esc does the same as the default button. A button has one shortcut, so this is another one that nobody sees.
    func onEscape(_ title: String, perform action: @escaping () -> Void) -> some View {
        background {
            Button(title, action: action).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
    }
}
