import AppCore
import AppKit
import PaneUI
import VFS

/// Shows what `FileCommandsModel` asks or says as an alert, one at a time. An `NSAlert` and not a SwiftUI one, whose
/// default button cannot be set with certainty: in a confirmation that must be the one that deletes nothing.
@MainActor final class FileCommandAlerts {
    typealias Respond = @MainActor (NSApplication.ModalResponse) -> Void

    private let commands: FileCommandsModel
    private let present: @MainActor (NSAlert, @escaping Respond) -> Void
    private let close: @MainActor (NSAlert) -> Void
    /// While it is up.
    private var shown: (prompt: FileCommandPrompt.ID, alert: NSAlert)?

    /// A sheet of the window of this model, whether that is key or not. The app is not activated.
    convenience init(commands: FileCommandsModel, window: @escaping @MainActor () -> NSWindow?) {
        self.init(commands: commands) { alert, respond in
            // Without a window nothing is deleted.
            guard let window = window() else { return respond(.abort) }
            Self.begin(alert, in: window, respond)
        } close: { alert in
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .abort)
        }
    }

    init(
        commands: FileCommandsModel, present: @escaping @MainActor (NSAlert, @escaping Respond) -> Void,
        close: @escaping @MainActor (NSAlert) -> Void
    ) {
        self.commands = commands
        self.present = present
        self.close = close
        follow()
    }

    static func begin(_ alert: NSAlert, in window: NSWindow, _ respond: @escaping Respond) {
        alert.beginSheetModal(for: window) { respond($0) }
        // As it presents itself, an alert with a destructive button takes Return from the others.
        alert.buttons.first?.keyEquivalent = "\r"
    }

    private func follow() {
        track(for: self) {
            _ = commands.prompt
        } onChange: { alerts in
            Task { [weak alerts] in alerts?.follow() }
        }
        update()
    }

    private func update() {
        let prompt = commands.prompt
        if let shown {
            guard shown.prompt != prompt?.id else { return }
            self.shown = nil
            close(shown.alert)
        }
        guard let prompt else { return }
        let content = FileCommandAlertContent(prompt.kind)
        let alert = Self.makeAlert(content)
        let id = prompt.id
        shown = (id, alert)
        present(alert) { [weak self, weak alert] response in
            // Not from an alert that has been answered or that the app has closed itself.
            guard let self, let alert, shown?.alert === alert else { return }
            shown = nil
            // Only the button that deletes confirms.
            if content.confirm != nil, response == .alertSecondButtonReturn {
                commands.confirm(id)
            } else {
                commands.dismiss(id)
            }
        }
    }

    /// With something to confirm, Cancel is first and has Return and Esc. No key presses the other button.
    static func makeAlert(_ content: FileCommandAlertContent) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = content.message
        guard let confirm = content.confirm else {
            alert.addButton(withTitle: String(localized: "fileCommand.ok", bundle: .module))
            alert.layout()
            return alert
        }
        let cancel = alert.addButton(withTitle: String(localized: "fileCommand.cancel", bundle: .module))
        cancel.keyEquivalent = "\r"
        let button = alert.addButton(withTitle: confirm)
        button.hasDestructiveAction = content.isDestructive
        button.keyEquivalent = ""
        alert.accessoryView = EscapeKey(cancel)
        alert.layout()
        alert.window.initialFirstResponder = cancel
        return alert
    }
}

/// A button has one key, and Cancel has Return here. This view, which has no size, presses it for Esc too.
private final class EscapeKey: NSView {
    private weak var button: NSButton?

    init(_ button: NSButton) {
        self.button = button
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.charactersIgnoringModifiers == "\u{1b}", let button else { return false }
        button.performClick(nil)
        return true
    }
}

/// The texts of one prompt of `FileCommandsModel`.
struct FileCommandAlertContent: Equatable {
    let title: String
    let message: String
    /// The button beside Cancel. nil for an alert that only says something.
    let confirm: String?
    let isDestructive: Bool

    init(_ kind: FileCommandPrompt.Kind) {
        switch kind {
        case .confirmDelete(let names, let reason):
            title = Self.deleteTitle(names, reason)
            let list = Self.list(names)
            message =
                reason == .permanent
                ? String(localized: "fileCommand.delete.message.noTrash \(list)", bundle: .module)
                : String(localized: "fileCommand.delete.message \(list)", bundle: .module)
            confirm = String(localized: "fileCommand.delete.confirm", bundle: .module)
            isDestructive = true
        case .failed(let failure, let error):
            title = Self.failureTitle(failure)
            message = Self.reason(error)
            confirm = nil
            isDestructive = false
        case .moveNeedsOneVolume:
            title = String(localized: "fileCommand.move.title", bundle: .module)
            message = String(localized: "fileCommand.move.text", bundle: .module)
            confirm = nil
            isDestructive = false
        case .promisedFilesMissing(let all):
            title =
                all
                ? String(localized: "fileCommand.promised.none.title", bundle: .module)
                : String(localized: "fileCommand.promised.some.title", bundle: .module)
            message =
                all
                ? String(localized: "fileCommand.promised.none.text", bundle: .module)
                : String(localized: "fileCommand.promised.some.text", bundle: .module)
            confirm = nil
            isDestructive = false
        case .cannotUndo(let direction, let obstacle):
            title = Self.undoTitle(direction)
            message = Self.undoObstacle(obstacle)
            confirm = nil
            isDestructive = false
        case .undoFailed(let direction, let names, let error):
            title = Self.undoTitle(direction)
            let reason = Self.reason(error)
            message = names.isEmpty ? reason : "\(Self.list(names))\n\n\(reason)"
            confirm = nil
            isDestructive = false
        }
    }

    private static func deleteTitle(_ names: [String], _ reason: FileCommandPrompt.DeleteReason) -> String {
        let count = names.count
        if count == 1, let only = names.first {
            let name = VisibleName.isolated(only)
            return switch reason {
            case .immediately:
                String(localized: "fileCommand.delete.title.immediately.one \(name)", bundle: .module)
            case .permanent: String(localized: "fileCommand.delete.title.permanent.one \(name)", bundle: .module)
            case .notTrashed: String(localized: "fileCommand.delete.title.notTrashed.one \(name)", bundle: .module)
            }
        }
        return switch reason {
        case .immediately: String(localized: "fileCommand.delete.title.immediately \(count)", bundle: .module)
        case .permanent: String(localized: "fileCommand.delete.title.permanent \(count)", bundle: .module)
        case .notTrashed: String(localized: "fileCommand.delete.title.notTrashed \(count)", bundle: .module)
        }
    }

    /// Up to five names, and how many more there are.
    private static func list(_ names: [String]) -> String {
        var entries = names.prefix(5).map {
            String(localized: "fileCommand.delete.name \(VisibleName.isolated($0))", bundle: .module)
        }
        if names.count > entries.count {
            let more = names.count - entries.count
            entries.append(String(localized: "fileCommand.delete.more \(more)", bundle: .module))
        }
        // Narrow has no "and", which the last entry can have already. In the language of the text around it.
        return entries.formatted(.list(type: .and, width: .narrow).locale(Locale(identifier: "en-GB")))
    }

    private static func reason(_ error: VFSError) -> String {
        error.transferReason ?? String(localized: "fileCommand.failed.text", bundle: .module)
    }

    private static func undoTitle(_ direction: UndoDirection) -> String {
        switch direction {
        case .undo: String(localized: "fileCommand.failed.undo", bundle: .module)
        case .redo: String(localized: "fileCommand.failed.redo", bundle: .module)
        }
    }

    private static func undoObstacle(_ obstacle: UndoObstacle) -> String {
        switch obstacle {
        case .folderIsMissing: String(localized: "fileCommand.undo.folderIsMissing", bundle: .module)
        case .itemsAreMissing: String(localized: "fileCommand.undo.itemsAreMissing", bundle: .module)
        case .needsOneVolume: String(localized: "fileCommand.undo.needsOneVolume", bundle: .module)
        }
    }

    private static func failureTitle(_ failure: FileCommandFailure) -> String {
        switch failure {
        case .copy: String(localized: "fileCommand.failed.copy", bundle: .module)
        case .move: String(localized: "fileCommand.failed.move", bundle: .module)
        case .trash: String(localized: "fileCommand.failed.trash", bundle: .module)
        case .delete: String(localized: "fileCommand.failed.delete", bundle: .module)
        case .rename: String(localized: "fileCommand.failed.rename", bundle: .module)
        case .newFolder: String(localized: "fileCommand.failed.newFolder", bundle: .module)
        case .newFile: String(localized: "fileCommand.failed.newFile", bundle: .module)
        case .duplicate: String(localized: "fileCommand.failed.duplicate", bundle: .module)
        case .link: String(localized: "fileCommand.failed.link", bundle: .module)
        }
    }
}

extension NewItemNames {
    static var localised: NewItemNames {
        NewItemNames(
            folder: String(localized: "newItem.folder", bundle: .module),
            file: String(localized: "newItem.file", bundle: .module))
    }
}
