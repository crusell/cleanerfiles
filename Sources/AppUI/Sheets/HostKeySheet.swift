import SwiftUI
import VFS

/// The sheet for an unknown host key and for a changed one. No key leads towards replacing a key: Return and Esc
/// disconnect, and in the confirmation step they go back. Every button waits for `inputGuard`, which the presenter
/// starts when the sheet has appeared. Its state belongs to one question: another one needs a new identity.
struct HostKeySheet: View {
    static let contentWidth: CGFloat = 520

    private let content: HostKeySheetContent
    private let inputGuard: InputGuard
    private let copy: (String) -> Void
    private let answer: (HostKeyDecision) -> Void

    @State private var confirming: Bool
    @State private var answered = false

    /// `confirming`: opens in the confirmation step, if the key can be replaced.
    init(
        request: HostKeyRequest, inputGuard: InputGuard, confirming: Bool = false,
        copy: @escaping (String) -> Void, answer: @escaping (HostKeyDecision) -> Void
    ) {
        content = HostKeySheetContent(request)
        self.inputGuard = inputGuard
        _confirming = State(initialValue: confirming)
        self.copy = copy
        self.answer = answer
    }

    var body: some View {
        Group {
            if let changed = content.changed {
                if confirming, changed.obstacle == nil {
                    SheetConfirmation(
                        title: changed.confirmTitle, text: changed.confirmText, backTitle: changed.backTitle,
                        confirmTitle: changed.confirmButton, back: { move(toConfirmation: false) },
                        confirm: { send(.replace) })
                } else {
                    changedStep(changed)
                }
            } else {
                unknownStep
            }
        }
        .frame(width: Self.contentWidth, alignment: .leading)
        .padding(20)
        .disabled(!inputGuard.isOpen)
    }

    private var unknownStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(content.title)
            SheetParagraph(content.body)
            VStack(alignment: .leading, spacing: 6) {
                SheetRow(label: content.addressLabel, value: content.address)
                SheetRow(label: content.keyTypeLabel, value: content.keyType)
                SheetRow(label: content.fingerprintLabel, value: content.fingerprint, isMonospaced: true)
            }
            HStack(spacing: 8) {
                Button(content.copyFingerprintTitle) { copy(content.fingerprint) }
                Spacer(minLength: 12)
                Button(content.cancelTitle) { send(.cancel) }.keyboardShortcut(.cancelAction)
                Button(content.connectOnceTitle) { send(.connectOnce) }
                Button(content.trustTitle) { send(.trust) }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func changedStep(_ changed: HostKeySheetContent.Changed) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetWarningHeading(label: content.warningLabel, title: content.title)
            SheetParagraph(content.body)
            // The request does not say of which type the trusted key is.
            key(changed.trustedHeading, type: nil, changed.trustedFingerprint, note: changed.trustedOn)
            key(changed.offeredHeading, type: content.keyType, content.fingerprint, note: nil, isOffered: true)
            if let obstacle = changed.obstacle {
                SheetParagraph(obstacle).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if changed.obstacle == nil {
                    Button(changed.replaceTitle, role: .destructive) { move(toConfirmation: true) }
                }
                Spacer(minLength: 12)
                Button(changed.copyTitle) { copy(changed.details) }
                Button(content.disconnectTitle) { send(.cancel) }.keyboardShortcut(.defaultAction)
            }
        }
        .onEscape(content.disconnectTitle) { send(.cancel) }
    }

    /// One of the two keys of the changed sheet. The heading says which, so the colour is not needed for that.
    /// For the elements see `SheetRow`.
    private func key(
        _ title: String, type: String?, _ fingerprint: String, note: String?, isOffered: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title).font(.subheadline).fontWeight(.semibold)
            if let type { Text(verbatim: type).foregroundStyle(.secondary) }
            Text(verbatim: fingerprint).monospaced().textSelection(.enabled)
                .foregroundStyle(isOffered ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                .fixedSize(horizontal: false, vertical: true)
            if let note { Text(verbatim: note).foregroundStyle(.secondary) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    /// Each step has just appeared, so the guard starts again.
    private func move(toConfirmation: Bool) {
        confirming = toConfirmation
        inputGuard.start()
    }

    private func send(_ decision: HostKeyDecision) {
        guard !answered, inputGuard.isOpen else { return }
        answered = true
        answer(decision)
    }
}
