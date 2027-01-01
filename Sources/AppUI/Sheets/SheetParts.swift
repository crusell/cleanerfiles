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

/// The heading of a sheet that warns, with a symbol that says so.
struct SheetWarningHeading: View {
    let label: String
    let title: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.red)
                .accessibilityLabel(label)
            SheetHeading(title)
        }
    }
}

struct SheetParagraph: View {
    private let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
    }
}

/// A label and its value. The texts stay elements of their own: a combined one leaves out a text that can be selected.
struct SheetRow: View {
    let label: String
    let value: String
    var isMonospaced = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
            Text(verbatim: value).monospaced(isMonospaced).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The second step of a sheet that warns. No key confirms: Return and Esc go back.
struct SheetConfirmation: View {
    let title: String
    let text: String
    let backTitle: String
    let confirmTitle: String
    let back: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(title)
            SheetParagraph(text)
            HStack(spacing: 8) {
                Spacer()
                Button(backTitle, action: back).keyboardShortcut(.defaultAction)
                Button(confirmTitle, role: .destructive, action: confirm)
            }
        }
        .onEscape(backTitle, perform: back)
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
