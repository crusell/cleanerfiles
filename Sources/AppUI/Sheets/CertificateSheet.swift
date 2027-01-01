import SwiftUI
import VFS

/// The sheet for a certificate that failed its check. No key accepts it: Return and Esc cancel, and in the
/// confirmation step of a changed certificate they go back. Every button waits for `inputGuard`, which the presenter
/// starts when the sheet has appeared. Its state belongs to one question: another one needs a new identity.
struct CertificateSheet: View {
    static let contentWidth: CGFloat = 520
    /// Above this the certificate scrolls, so that long names or a long chain leave the buttons on the screen.
    private static let detailsHeight: CGFloat = 300

    private let content: CertificateSheetContent
    private let inputGuard: InputGuard
    private let answer: (CertificateDecision) -> Void

    @State private var confirming: Bool
    @State private var showingChain = false
    @State private var answered = false

    /// `confirming`: opens in the confirmation step, if the certificate has one.
    init(
        request: CertificateRequest, inputGuard: InputGuard, confirming: Bool = false,
        answer: @escaping (CertificateDecision) -> Void
    ) {
        content = CertificateSheetContent(request)
        self.inputGuard = inputGuard
        _confirming = State(initialValue: confirming)
        self.answer = answer
    }

    var body: some View {
        Group {
            if confirming, content.canContinue, let confirmation = content.confirmation {
                confirmationStep(confirmation)
            } else {
                certificateStep
            }
        }
        .frame(width: Self.contentWidth, alignment: .leading)
        .padding(20)
        .disabled(!inputGuard.isOpen)
    }

    private var certificateStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if content.confirmation != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.red)
                        .accessibilityLabel(content.warningLabel)
                }
                SheetHeading(content.title)
            }
            paragraph(content.body)
            ScrollView {
                details.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: Self.detailsHeight)
            .fixedSize(horizontal: false, vertical: true)
            if content.canContinue, let note = content.note { paragraph(note) }
            buttons
        }
        .onEscape(content.cancelTitle) { send(.cancel) }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            group(content.leafLabel, content.leaf)
            if let missing = content.missing { paragraph(missing) }
            if showingChain {
                Divider()
                Text(verbatim: content.detailsLabel).font(.subheadline).fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(content.chain.enumerated()), id: \.offset) { _, certificate in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: certificate.heading).font(.subheadline).foregroundStyle(.secondary)
                        group(certificate.heading, certificate.rows)
                    }
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            // A changed certificate has the way on at the leading edge, as a changed host key has.
            if content.canContinue, content.confirmation != nil {
                Button(content.continueTitle, role: .destructive) { move(toConfirmation: true) }
            }
            if content.canContinue {
                Button(showingChain ? content.hideTitle : content.showTitle) { showingChain.toggle() }
                    .accessibilityValue(showingChain ? content.shownState : content.hiddenState)
            }
            Spacer(minLength: 12)
            Button(content.cancelTitle) { send(.cancel) }.keyboardShortcut(.defaultAction)
            if content.canContinue, content.confirmation == nil {
                Button(content.continueTitle) { send(.accept) }
            }
        }
    }

    private func confirmationStep(_ confirmation: CertificateSheetContent.Confirmation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeading(confirmation.title)
            paragraph(confirmation.text)
            HStack(spacing: 8) {
                Spacer()
                Button(confirmation.backTitle) { move(toConfirmation: false) }.keyboardShortcut(.defaultAction)
                Button(confirmation.button, role: .destructive) { send(.accept) }
            }
        }
        .onEscape(confirmation.backTitle) { move(toConfirmation: false) }
    }

    private func paragraph(_ text: String) -> some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
    }

    /// The texts stay elements of their own: a combined one leaves out a text that can be selected.
    private func group(_ label: String, _ rows: [CertificateSheetContent.Row]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(rows, id: \.self) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: row.label).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                    Text(verbatim: row.value).monospaced(row.isMonospaced).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    /// Each step has just appeared, so the guard starts again.
    private func move(toConfirmation: Bool) {
        confirming = toConfirmation
        inputGuard.start()
    }

    private func send(_ decision: CertificateDecision) {
        guard !answered, inputGuard.isOpen else { return }
        answered = true
        answer(decision)
    }
}
