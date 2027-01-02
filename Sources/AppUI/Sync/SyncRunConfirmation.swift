import AppCore
import EngineProtocol
import SwiftUI

/// What the user is asked before a run that deletes (design-spec.md section 13.2). All numbers are those of
/// `SyncPreview`: items, with everything in a folder.
struct SyncRunConfirmation: Equatable {
    /// What is deleted on one side.
    struct Deletion: Equatable {
        let side: SyncSide
        let items: Int
        let goesToTrash: Bool
    }

    let isMirror: Bool
    /// Of both sides together.
    let items: Int
    /// Only the sides that lose something, the left one first.
    let deletions: [Deletion]
    /// The source folder of a Mirror has nothing in it, so nothing on the other side has a partner.
    let isSourceEmpty: Bool

    /// nil when the run needs no question: nothing is deleted, or it is no Mirror and all of it goes to the Trash.
    @MainActor init?(_ session: SyncSessionModel) {
        guard let spec = session.plan?.spec, let preview = session.preview, preview.isComplete else { return nil }
        let deletions = SyncSide.allCases.compactMap { side -> Deletion? in
            guard let items = preview.deletions[side], items > 0 else { return nil }
            return Deletion(side: side, items: items, goesToTrash: session.movesDeletionsToTrash(on: side))
        }
        isMirror = spec.mode == .mirror
        guard !deletions.isEmpty, isMirror || deletions.contains(where: { !$0.goesToTrash }) else { return nil }
        self.deletions = deletions
        items = preview.counts.delete
        isSourceEmpty = preview.isSourceEmpty
    }

    var title: String {
        guard let only = deletions.first, deletions.count == 1 else {
            return SyncWindowTexts.text(
                isMirror ? "sync.confirm.mirror.both \(items)" : "sync.confirm.delete.both \(items)")
        }
        return switch (isMirror, only.side) {
        case (true, .left): SyncWindowTexts.text("sync.confirm.mirror.left \(only.items)")
        case (true, .right): SyncWindowTexts.text("sync.confirm.mirror.right \(only.items)")
        case (false, .left): SyncWindowTexts.text("sync.confirm.delete.left \(only.items)")
        case (false, .right): SyncWindowTexts.text("sync.confirm.delete.right \(only.items)")
        }
    }

    /// From top to bottom.
    var paragraphs: [String] {
        var paragraphs: [String] = []
        // An empty source has nothing that could be copied back, so only the other side loses something.
        if isSourceEmpty, let other = deletions.first {
            paragraphs.append(
                other.side == .right
                    ? SyncWindowTexts.text("sync.confirm.empty.left \(other.items)")
                    : SyncWindowTexts.text("sync.confirm.empty.right \(other.items)"))
        }
        return paragraphs
            + deletions.map { deletion in
                switch (deletion.side, deletion.goesToTrash) {
                case (.left, true): SyncWindowTexts.text("sync.confirm.trash.left \(deletion.items)")
                case (.right, true): SyncWindowTexts.text("sync.confirm.trash.right \(deletion.items)")
                case (.left, false): SyncWindowTexts.text("sync.confirm.forGood.left \(deletion.items)")
                case (.right, false): SyncWindowTexts.text("sync.confirm.forGood.right \(deletion.items)")
                }
            }
    }

    var confirmTitle: String {
        isMirror
            ? SyncWindowTexts.text("sync.confirm.mirror.button \(items)")
            : SyncWindowTexts.text("sync.run.delete \(items)")
    }
}

/// Return and Esc cancel; no key confirms.
struct SyncRunConfirmationView: View {
    let confirmation: SyncRunConfirmation
    let review: () -> Void
    let cancel: () -> Void
    let run: () -> Void

    var body: some View {
        let cancelTitle = SyncWindowTexts.text("sync.cancel")
        VStack(alignment: .leading, spacing: 12) {
            SheetWarningHeading(label: SyncWindowTexts.text("sync.confirm.warning"), title: confirmation.title)
            ForEach(confirmation.paragraphs, id: \.self) { SheetParagraph($0) }
            HStack(spacing: 8) {
                Button(SyncWindowTexts.text("sync.confirm.review"), action: review)
                Spacer()
                Button(cancelTitle, action: cancel).keyboardShortcut(.defaultAction)
                Button(confirmation.confirmTitle, role: .destructive, action: run)
            }
        }
        .onEscape(cancelTitle, perform: cancel)
        .padding(20)
        .frame(width: 480)
    }
}
