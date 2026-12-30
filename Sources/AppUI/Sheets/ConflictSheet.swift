import AppKit
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// The content of the conflict sheet and of the resume sheet. Return takes the default of the content, which never
/// destroys data, and Esc decides nothing. Its state belongs to one question: another one needs a new identity.
struct ConflictSheet: View {
    /// The row of buttons for a folder must fit in it.
    static let contentWidth: CGFloat = 520

    private let content: ConflictSheetContent
    private let answer: (ConflictDecision, Bool) -> Void
    private let later: () -> Void

    @State private var applyToAll = false
    @State private var confirming: Bool
    @State private var answered = false

    /// `confirming`: opens in the confirmation step. `later`: Esc.
    init(
        conflict: Conflict, job: Job?, remaining: Int, confirming: Bool = false,
        answer: @escaping (ConflictDecision, _ applyToAll: Bool) -> Void, later: @escaping () -> Void
    ) {
        content = ConflictSheetContent(conflict, job: job, remaining: remaining)
        _confirming = State(initialValue: confirming)
        self.answer = answer
        self.later = later
    }

    var body: some View {
        Group {
            if confirming, let step = content.confirmation {
                confirmationStep(step)
            } else {
                choiceStep
            }
        }
        .frame(width: Self.contentWidth)
        .padding(20)
    }

    private var choiceStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                heading(content.title)
                if let subtitle = content.subtitle {
                    Text(subtitle).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(subtitle)
                        .accessibilityLabel(subtitle)
                }
            }
            HStack(alignment: .top, spacing: 12) {
                CardView(card: content.sourceCard)
                CardView(card: content.destinationCard)
            }
            .fixedSize(horizontal: false, vertical: true)
            ForEach(content.notes, id: \.self) { note in
                Text(note).fixedSize(horizontal: false, vertical: true)
            }
            if let title = content.applyToAllTitle {
                Toggle(title, isOn: $applyToAll)
            }
            ConflictButtons(content: content, later: later) { choice in
                if isForAll ? choice.needsConfirmationForAll : choice.needsConfirmation {
                    confirming = true
                } else {
                    send(choice.decision)
                }
            }
        }
    }

    private func confirmationStep(_ step: ConflictSheetContent.Confirmation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(step.title)
            Text(step.text).fixedSize(horizontal: false, vertical: true)
            if isForAll, let applyToAllText = step.applyToAllText {
                Text(applyToAllText).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer()
                Button(step.backTitle) { confirming = false }.keyboardShortcut(.defaultAction)
                Button(step.confirmTitle, role: .destructive) { send(step.decision) }
            }
        }
        // A button has one shortcut, and Esc goes back as well.
        .background {
            Button(step.backTitle) { confirming = false }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private var isForAll: Bool { applyToAll && content.applyToAllTitle != nil }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).lineLimit(4).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
            .help(title).accessibilityLabel(title).accessibilityAddTraits(.isHeader)
    }

    private func send(_ decision: ConflictDecision) {
        guard !answered else { return }
        answered = true
        answer(decision, decision != .stop && isForAll)
    }
}

/// The row of buttons.
struct ConflictButtons: View {
    let content: ConflictSheetContent
    let later: () -> Void
    let choose: (ConflictSheetContent.Choice) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(content.choices.filter { $0.decision == .stop }) { button($0) }
            Button(ConflictSheetContent.laterTitle()) { later() }.keyboardShortcut(.cancelAction)
            Spacer(minLength: 12)
            if let replaceFolder = content.choices.first(where: { $0.decision == .replaceFolder }) {
                Menu(ConflictSheetContent.optionsTitle()) { button(replaceFolder) }.fixedSize()
            }
            ForEach(content.choices.filter { $0.decision != .stop && $0.decision != .replaceFolder }) { button($0) }
        }
    }

    @ViewBuilder private func button(_ choice: ConflictSheetContent.Choice) -> some View {
        let button = Button(choice.title) { choose(choice) }.disabled(!choice.isEnabled)
        if choice.decision == content.defaultDecision {
            button.keyboardShortcut(.defaultAction)
        } else {
            button
        }
    }
}

private struct CardView: View {
    let card: ConflictSheetContent.Card

    @Environment(\.displayScale) private var scale
    @Environment(\.colorScheme) private var colorScheme
    @State private var icon: (file: URL, image: NSImage)?

    private static let iconSize: CGFloat = 48
    private static let typeIcons = TypeIcons()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(card.heading).font(.subheadline).foregroundStyle(.secondary)
            Image(
                nsImage: icon.flatMap { $0.file == card.file ? $0.image : nil } ?? Self.typeIcons.icon(for: card.type)
            )
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: Self.iconSize, height: Self.iconSize)
            .accessibilityHidden(true)
            Text(card.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(card.name)
                .accessibilityLabel(card.name)
            if let size = card.size { Text(size) }
            if let date = card.date { Text(date) }
            if let missing = card.missing {
                Text(missing).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(card.labels, id: \.self) { label in
                Text(label).font(.callout).fontWeight(.semibold)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.heading)
        .task(id: card.file) { await loadIcon() }
    }

    /// Both are made off the main actor.
    private func loadIcon() async {
        guard let file = card.file else { return }
        let drawing = LocalIcons.Drawing(
            size: Self.iconSize, scale: scale, appearance: colorScheme == .dark ? .darkAqua : .aqua)
        var image = await LocalIcons.quickLookThumbnail(file, drawing)
        if image == nil { image = await LocalIcons.effectiveIcon(file) }
        if let image, !Task.isCancelled { icon = (file, image) }
    }
}
