import AppCore
import AppKit
import ConnectionStore
import SwiftUI
import VFS

/// The Connect to Server sheet of a main window (ui.md section 7). Apart from the window, as `WindowTitle` is.
struct ConnectToServerSheets: ViewModifier {
    let window: MainWindow
    /// To be opened once the sheet has gone: the questions of the connection come as sheets of the same window.
    @State private var chosen: QuickConnectModel.Choice?

    func body(content: Content) -> some View {
        @Bindable var model = window.model
        content.sheet(item: $model.connectSheet, onDismiss: open) { sheet in
            ConnectToServerSheet(model: sheet) {
                chosen = sheet.choice
                window.model.connectSheet = nil
            } cancel: {
                window.model.connectSheet = nil
            }
        }
    }

    private func open() {
        guard let choice = chosen else { return }
        chosen = nil
        Task { await window.open(choice) }
    }
}

struct ConnectToServerSheet: View {
    @Bindable var model: QuickConnectModel
    let connect: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(String(localized: "quickConnect.title", bundle: .module))
            AddressField(model: model)
            if let message = Self.message(for: model.input) {
                Text(message).foregroundStyle(.secondary)
            }
            let matches = model.matches
            if !matches.isEmpty { list(matches) }
            if case .connection = model.input {
                Toggle(String(localized: "quickConnect.save", bundle: .module), isOn: $model.saves)
            }
            HStack {
                Spacer()
                Button(String(localized: "quickConnect.cancel", bundle: .module), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "quickConnect.connect", bundle: .module), action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.choice == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    /// Without the text, which can be anything.
    static func message(for input: QuickConnect) -> String? {
        switch input {
        case .invalidURL: String(localized: "quickConnect.invalidURL", bundle: .module)
        case .unsupportedScheme: String(localized: "quickConnect.unsupportedScheme", bundle: .module)
        case .empty, .search, .connection: nil
        }
    }

    private func list(_ matches: [ConnectionSpec]) -> some View {
        ScrollViewReader { proxy in
            List(matches, selection: $model.selection) { connection in
                Label {
                    VStack(alignment: .leading) {
                        Text(verbatim: VisibleName.isolated(connection.name))
                        Text(
                            ConnectionListTexts.detail(
                                VisibleName.isolated(connection.host), ConnectionListTexts.detail(connection))
                        )
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                } icon: {
                    Image(systemName: ConnectionListTexts.symbol(connection.protocol))
                }
                .accessibilityElement(children: .combine)
            }
            .frame(height: 180)
            .accessibilityLabel(String(localized: "quickConnect.list", bundle: .module))
            .onChange(of: model.selection) { _, selection in
                if let selection { proxy.scrollTo(selection) }
            }
        }
    }
}

/// An AppKit field: it shows at once what the model has made of the text, and it has no undo, which would bring back a
/// password that the model has removed.
private struct AddressField: NSViewRepresentable {
    let model: QuickConnectModel

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var model: QuickConnectModel

        init(_ model: QuickConnectModel) { self.model = model }

        func control(_ control: NSControl, textShouldBeginEditing fieldEditor: NSText) -> Bool {
            (fieldEditor as? NSTextView)?.allowsUndo = false
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.text = field.stringValue
            guard field.stringValue != model.text else { return }
            if let editor = field.currentEditor() {
                editor.string = model.text
                editor.undoManager?.removeAllActions()
            } else {
                field.stringValue = model.text
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): move(by: -1)
            case #selector(NSResponder.moveDown(_:)): move(by: 1)
            default: return false
            }
            return true
        }

        private func move(by offset: Int) {
            let matches = model.matches
            guard let index = matches.firstIndex(where: { $0.id == model.selection }) else { return }
            model.selection = matches[min(max(index + offset, 0), matches.count - 1)].id
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> Field {
        let field = Field(string: model.text)
        field.placeholderString = String(localized: "quickConnect.placeholder", bundle: .module)
        field.setAccessibilityLabel(String(localized: "quickConnect.field", bundle: .module))
        field.cell?.allowsUndo = false
        field.cell?.isScrollable = true
        field.isAutomaticTextCompletionEnabled = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.model = model
        if field.stringValue != model.text { field.stringValue = model.text }
    }
}
