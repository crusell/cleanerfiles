import AppCore
import SwiftUI
import VFS

/// The result of the last Test Connection or Connect, and the buttons (design-spec.md section 10.1).
struct ConnectionEditorFooter: View {
    let model: ConnectionsModel
    let editor: ConnectionEditorModel
    /// A field has the focus, so that Return commits it and does not connect.
    let isEditing: Bool
    /// Commits the field that has the focus.
    let endEditing: () -> Void
    let connect: () -> Void

    @State private var showsDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure = model.connectFailure(of: editor.draft.id) {
                banner(ConnectionEditorTexts.failure(failure, of: editor.draft.protocol), dismiss: dismissFailure)
            } else if case .succeeded(let duration) = model.test.state {
                banner(ConnectionEditorTexts.success(after: duration))
            } else if case .failed(let error) = model.test.state {
                banner(ConnectionEditorTexts.failure(error, of: editor.draft.protocol))
            }
            buttons
        }
        .padding(12)
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if editor.draft.protocol.canBeTested {
                test
            }
            Spacer()
            Button(ConnectionEditorTexts.text("connections.editor.duplicate")) {
                endEditing()
                Task {
                    await editor.finish()
                    _ = await model.list.duplicate(editor.draft.id)
                }
            }
            .disabled(!editor.isSaved)
            if model.connecting == editor.draft.id {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(ConnectionEditorTexts.text("connections.editor.connecting"))
            }
            Button(ConnectionEditorTexts.text("connections.editor.connect")) {
                endEditing()
                connect()
            }
            .keyboardShortcut(isEditing ? nil : .defaultAction)
            .disabled(model.target == nil || !editor.isComplete || model.connecting == editor.draft.id)
            .help(
                !editor.isComplete
                    ? ConnectionEditorTexts.text("connections.editor.incomplete")
                    : model.target == nil ? ConnectionEditorTexts.text("connections.editor.connect.noWindow") : "")
        }
    }

    private func dismissFailure() { model.dismissConnectFailure(of: editor.draft.id) }

    @ViewBuilder private var test: some View {
        if model.test.state == .testing {
            Button {
            } label: {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: ConnectionEditorTexts.text("connections.editor.testing"))
                }
            }
            .disabled(true)
            .accessibilityLabel(ConnectionEditorTexts.text("connections.editor.testing"))
            Button(ConnectionEditorTexts.text("connections.editor.cancel")) { model.test.cancel() }
        } else {
            Button(ConnectionEditorTexts.text("connections.editor.test")) {
                endEditing()
                dismissFailure()
                model.startTest()
            }
            .disabled(!editor.isComplete)
            .help(
                ConnectionEditorTexts.text(
                    editor.isComplete ? "connections.editor.test.help" : "connections.editor.incomplete"))
        }
    }

    private func banner(_ content: ConnectionEditorTexts.Banner, dismiss: (() -> Void)? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: content.isSuccess ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(content.isSuccess ? .green : .red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: content.title).bold()
                if let message = content.message {
                    Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let detail = content.detail {
                Button(ConnectionEditorTexts.text("connections.editor.result.details")) { showsDetail = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsDetail) {
                        Text(verbatim: detail).monospaced().textSelection(.enabled).padding()
                    }
            }
            if let dismiss {
                Button(ConnectionEditorTexts.text("connections.editor.result.dismiss"), action: dismiss)
            }
        }
        .padding(8)
        .background(content.isSuccess ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.red.opacity(0.12)))
        .clipShape(.rect(cornerRadius: 6))
    }
}
