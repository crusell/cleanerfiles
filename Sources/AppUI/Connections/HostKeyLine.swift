import AppCore
import Diagnostics
import SwiftUI
import VFS

/// The app's own entry for the host: read-only, with the whole fingerprint behind Show and Forget, which asks first
/// (protocols.md section 2.1).
struct HostKeyLine: View {
    let keys: [KnownHost]
    let forget: (KnownHost) -> Void

    @State private var shown: KnownHost?
    @State private var forgetting: KnownHost?

    private var label: String { ConnectionEditorTexts.text("connections.editor.hostKey") }

    var body: some View {
        if keys.isEmpty {
            LabeledContent(label) {
                Text(verbatim: ConnectionEditorTexts.text("connections.editor.hostKey.none"))
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(keys, id: \.fingerprint, content: line)
        }
    }

    private func line(_ key: KnownHost) -> some View {
        LabeledContent(label) {
            HStack {
                Text(
                    verbatim: VisibleName.isolated(
                        "\(key.keyType) \(ConnectionEditorTexts.shortened(key.fingerprint))")
                )
                .monospaced()
                Button(ConnectionEditorTexts.text("connections.editor.hostKey.show")) { shown = key }
                    .popover(isPresented: isPresented($shown, key)) {
                        Text(verbatim: ServerText.escaped(key.fingerprint)).monospaced().textSelection(.enabled)
                            .padding()
                    }
                Button(ConnectionEditorTexts.text("connections.editor.hostKey.forget")) { forgetting = key }
                    .confirmationDialog(
                        ConnectionEditorTexts.text(
                            "connections.editor.hostKey.confirm.title \(VisibleName.isolated(key.hostPattern))"),
                        isPresented: isPresented($forgetting, key)
                    ) {
                        Button(
                            ConnectionEditorTexts.text("connections.editor.hostKey.confirm.button"), role: .destructive
                        ) { forget(key) }
                        Button(ConnectionEditorTexts.text("connections.editor.cancel"), role: .cancel) {}
                    } message: {
                        Text(verbatim: ConnectionEditorTexts.text("connections.editor.hostKey.confirm.text"))
                    }
            }
        }
    }

    private func isPresented(_ state: Binding<KnownHost?>, _ key: KnownHost) -> Binding<Bool> {
        Binding(get: { state.wrappedValue == key }, set: { if !$0 { state.wrappedValue = nil } })
    }
}
