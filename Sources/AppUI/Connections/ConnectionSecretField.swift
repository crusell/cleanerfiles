import AppCore
import Credentials
import Diagnostics
import SwiftUI

/// A password or a passphrase. The typed text leaves the view once, as a `Secret`, and is emptied at once. A stored
/// secret is never shown, only replaced or forgotten.
struct ConnectionSecretField: View {
    let editor: ConnectionEditorModel
    let field: ConnectionEditorField
    let focus: FocusState<ConnectionEditorField?>.Binding

    @State private var typed = ""

    private var isPassword: Bool { field == .password }
    private var state: ConnectionEditorModel.SecretState {
        isPassword ? editor.passwordState : editor.passphraseState
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SecureField(
                ConnectionEditorTexts.label(field), text: $typed,
                prompt: state == .stored ? Text(verbatim: "••••••••") : nil
            )
            .focused(focus, equals: field)
            .onSubmit(commit)
            .onChange(of: focus.wrappedValue) { old, new in
                if old == field, new != field { commit() }
            }
            .onDisappear { typed = "" }
            // Only a saved connection has a Keychain item.
            .disabled(!editor.isSaved)
            .accessibilityLabel(ConnectionEditorTexts.label(field))
            note
        }
    }

    @ViewBuilder private var note: some View {
        if !editor.isSaved {
            caption(ConnectionEditorTexts.text("connections.editor.secret.notYet"))
        } else if state == .stored {
            HStack {
                caption(ConnectionEditorTexts.text("connections.editor.secret.stored"))
                Spacer()
                Button(
                    ConnectionEditorTexts.text(
                        isPassword
                            ? "connections.editor.secret.forgetPassword"
                            : "connections.editor.secret.forgetPassphrase")
                ) {
                    if isPassword { editor.forgetPassword() } else { editor.forgetPassphrase() }
                }
            }
        } else if case .notSaved = state {
            Label(
                ConnectionEditorTexts.text(
                    isPassword
                        ? "connections.editor.secret.passwordNotSaved"
                        : "connections.editor.secret.passphraseNotSaved"),
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func commit() {
        guard !typed.isEmpty else { return }
        let secret = Secret(bytes: typed.utf8)
        typed = ""
        editor.replaceSecret(secret, for: field)
    }
}
