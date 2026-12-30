import AppKit
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// The content of the conflict sheet and of the resume sheet. Return takes the default of the content, which never
/// destroys data, and Esc decides nothing.
struct ConflictSheet: View {
    /// The row of buttons for a folder must fit in it.
    static let contentWidth: CGFloat = 520

    private let conflict: Conflict
    private let content: ConflictSheetContent
    private let confirming: Bool
    private let answer: (ConflictDecision, Bool) -> Void
    private let later: () -> Void

    /// `later`: Esc.
    init(
        conflict: Conflict, job: Job?, remaining: Int, answer: @escaping (ConflictDecision, _ applyToAll: Bool) -> Void,
        later: @escaping () -> Void
    ) {
        self.init(
            conflict: conflict, job: job, remaining: remaining, confirming: false, answer: answer, later: later)
    }

    /// `confirming`: opens in the confirmation step.
    init(
        conflict: Conflict, job: Job?, remaining: Int, confirming: Bool,
        answer: @escaping (ConflictDecision, Bool) -> Void, later: @escaping () -> Void
    ) {
        self.conflict = conflict
        content = ConflictSheetContent(conflict, job: job, remaining: remaining)
        self.confirming = confirming
        self.answer = answer
        self.later = later
    }

    var body: some View {
        SheetBody(
            content: content,
            question: Question(
                source: conflict.source, destination: conflict.destination, canResume: conflict.canResume),
            confirming: confirming, answer: answer, later: later
        )
        // The checkbox and the step belong to one item and kind.
        .id("\(conflict.jobID) \(conflict.itemID) \(conflict.kind) \(conflict.isAboutOldFile)")
    }
}

/// What a confirmation is about. A newer question for the same item is not confirmed by it.
private struct Question: Equatable {
    let source: Entry?
    let destination: Entry?
    let canResume: Bool
}

private struct SheetBody: View {
    let content: ConflictSheetContent
    let question: Question
    let answer: (ConflictDecision, Bool) -> Void
    let later: () -> Void

    @State private var applyToAll = false
    @State private var confirmed: Question?
    @State private var answered = false

    init(
        content: ConflictSheetContent, question: Question, confirming: Bool,
        answer: @escaping (ConflictDecision, Bool) -> Void, later: @escaping () -> Void
    ) {
        self.content = content
        self.question = question
        self.answer = answer
        self.later = later
        _confirmed = State(initialValue: confirming ? question : nil)
    }

    var body: some View {
        Group {
            if confirmed == question, let step = content.confirmation {
                confirmationStep(step)
            } else {
                choiceStep
            }
        }
        .frame(width: ConflictSheet.contentWidth)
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
                if choice.needsConfirmation {
                    confirmed = question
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
            if applyToAll {
                Text(step.applyToAllText).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer()
                Button(step.backTitle) { confirmed = nil }.keyboardShortcut(.defaultAction)
                Button(step.confirmTitle, role: .destructive) { send(step.decision) }
            }
        }
        // A button has one shortcut, and Esc goes back as well.
        .background {
            Button(step.backTitle) { confirmed = nil }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).lineLimit(4).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
            .help(title).accessibilityLabel(title).accessibilityAddTraits(.isHeader)
    }

    private func send(_ decision: ConflictDecision) {
        guard !answered else { return }
        answered = true
        answer(decision, decision != .stop && content.applyToAllTitle != nil && applyToAll)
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
