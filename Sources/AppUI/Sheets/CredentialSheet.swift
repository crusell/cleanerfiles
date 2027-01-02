import Diagnostics
import SwiftUI

/// The sheet that asks for a password, a passphrase, the keys of S3 or a one-time code. The typed text leaves the view
/// once, as a `Secret`, and is emptied whenever the sheet is done with. Its state belongs to one question: another one needs a new
/// identity.
struct CredentialSheet: View {
    static let contentWidth: CGFloat = 420

    private let content: CredentialSheetContent
    private let submit: (Secret, Secret?, Bool) -> Void
    private let cancel: () -> Void

    @State private var typed = ""
    @State private var token = ""
    @State private var remember = true
    @State private var answered = false
    @FocusState private var isFocused: Bool

    init(
        content: CredentialSheetContent,
        submit: @escaping (Secret, _ sessionToken: Secret?, _ remember: Bool) -> Void,
        cancel: @escaping () -> Void
    ) {
        self.content = content
        self.submit = submit
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                SheetHeading(content.title)
                Text(verbatim: content.subtitle).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    .help(content.subtitle)
            }
            if let quote = content.quote {
                serverPrompt(quote)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
                if let user = content.user {
                    GridRow {
                        Text(verbatim: content.userLabel).gridColumnAlignment(.trailing)
                        Text(verbatim: user).lineLimit(1).truncationMode(.middle).help(user)
                            .accessibilityLabel(content.userLabel).accessibilityValue(user)
                    }
                }
                GridRow {
                    Text(verbatim: content.fieldLabel).gridColumnAlignment(.trailing)
                    // Also for a code: the request does not say whether the answer may be shown.
                    SecureField(content.fieldLabel, text: $typed)
                        .labelsHidden()
                        .focused($isFocused)
                        .accessibilityLabel(content.fieldLabel)
                }
                if let label = content.tokenLabel {
                    GridRow {
                        Text(verbatim: label).gridColumnAlignment(.trailing)
                        SecureField(label, text: $token).labelsHidden().accessibilityLabel(label)
                    }
                }
            }
            if let title = content.rememberTitle {
                Toggle(title, isOn: $remember)
            }
            if let message = content.message {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        .accessibilityLabel(content.warningLabel)
                    Text(verbatim: message).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(content.cancelTitle) { close() }.keyboardShortcut(.cancelAction)
                Button(content.submitTitle) { send() }.keyboardShortcut(.defaultAction).disabled(!isComplete)
            }
        }
        .frame(width: Self.contentWidth, alignment: .leading)
        .padding(20)
        .onAppear { isFocused = true }
        .onDisappear { empty() }
    }

    private var isComplete: Bool { !typed.isEmpty && (content.tokenLabel == nil || !token.isEmpty) }

    private func empty() {
        typed = ""
        token = ""
    }

    /// Set apart from the text of the app: a source line, and the quotation in another face on its own ground.
    private func serverPrompt(_ quote: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let source = content.quoteSource {
                Text(verbatim: source).font(.subheadline).foregroundStyle(.secondary)
            }
            Text(verbatim: quote).monospaced().fixedSize(horizontal: false, vertical: true)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
        }
        .accessibilityElement(children: .combine)
    }

    private func send() {
        guard !answered, isComplete else { return }
        answered = true
        let secret = Secret(bytes: typed.utf8)
        let sessionToken = content.tokenLabel == nil ? nil : Secret(bytes: token.utf8)
        empty()
        submit(secret, sessionToken, content.rememberTitle != nil && remember)
    }

    private func close() {
        empty()
        guard !answered else { return }
        answered = true
        cancel()
    }
}
