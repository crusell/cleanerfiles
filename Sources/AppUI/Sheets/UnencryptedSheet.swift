import SwiftUI
import VFS

/// The warning before the first password of an unencrypted connection. No key accepts it: Return and Esc cancel. Both
/// buttons wait for `inputGuard`, which the presenter starts when the sheet has appeared.
struct UnencryptedSheet: View {
    static let contentWidth: CGFloat = 460

    private let content: UnencryptedSheetContent
    private let inputGuard: InputGuard
    /// true: Connect Anyway.
    private let answer: (Bool) -> Void

    @State private var answered = false

    init(content: UnencryptedSheetContent, inputGuard: InputGuard, answer: @escaping (Bool) -> Void) {
        self.content = content
        self.inputGuard = inputGuard
        self.answer = answer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetWarningHeading(label: content.warningLabel, title: content.title)
            SheetParagraph(content.body)
            SheetRow(label: content.addressLabel, value: content.address)
            if let note = content.note { SheetParagraph(note) }
            HStack(spacing: 8) {
                Spacer(minLength: 12)
                Button(content.cancelTitle) { send(false) }.keyboardShortcut(.defaultAction)
                Button(content.connectTitle) { send(true) }
            }
        }
        .onEscape(content.cancelTitle) { send(false) }
        .frame(width: Self.contentWidth, alignment: .leading)
        .padding(20)
        .disabled(!inputGuard.isOpen)
    }

    private func send(_ connects: Bool) {
        guard !answered, inputGuard.isOpen else { return }
        answered = true
        answer(connects)
    }
}
