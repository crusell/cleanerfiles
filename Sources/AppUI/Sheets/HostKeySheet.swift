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
                    confirmationStep(changed)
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
            heading(content.title)
            paragraph(content.body)
            VStack(alignment: .leading, spacing: 6) {
                row(content.addressLabel, content.address)
                row(content.keyTypeLabel, content.keyType)
                row(content.fingerprintLabel, content.fingerprint, monospaced: true)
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
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.red)
                    .accessibilityLabel(content.warningLabel)
                heading(content.title)
            }
            paragraph(content.body)
            // The request does not say of which type the trusted key is.
            key(changed.trustedHeading, type: nil, changed.trustedFingerprint, note: changed.trustedOn)
            key(changed.offeredHeading, type: content.keyType, content.fingerprint, note: nil, isOffered: true)
            if let obstacle = changed.obstacle {
                paragraph(obstacle).textSelection(.enabled)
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
        // A button has one shortcut, and Esc disconnects as well.
        .background { escape(content.disconnectTitle) { send(.cancel) } }
    }

    private func confirmationStep(_ changed: HostKeySheetContent.Changed) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(changed.confirmTitle)
            paragraph(changed.confirmText)
            HStack(spacing: 8) {
                Spacer()
                Button(changed.backTitle) { move(toConfirmation: false) }.keyboardShortcut(.defaultAction)
                Button(changed.confirmButton, role: .destructive) { send(.replace) }
            }
        }
        .background { escape(changed.backTitle) { move(toConfirmation: false) } }
    }

    private func escape(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
    }

    private func heading(_ title: String) -> some View {
        Text(verbatim: title).font(.headline).lineLimit(4).truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true).help(title).accessibilityAddTraits(.isHeader)
    }

    private func paragraph(_ text: String) -> some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
    }

    /// Its texts stay elements of their own: a combined one leaves out a text that can be selected.
    private func row(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
            Text(verbatim: value).monospaced(monospaced).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One of the two keys of the changed sheet. The heading says which, so the colour is not needed for that.
    /// For the elements see `row`.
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
