import AppCore
import AppKit
import PaneUI

/// Shows the questions and messages of `RemoteEditRegistry` as alerts that do not block the main actor, one at a time.
@MainActor final class RemoteEditPrompt {
    private let edits: RemoteEditRegistry
    private let present: @MainActor (NSAlert, @escaping QuitPrompt.Respond) -> Void
    private var isShowing = false

    convenience init(edits: RemoteEditRegistry) {
        self.init(edits: edits, present: AlertPresenter().present)
    }

    init(
        edits: RemoteEditRegistry, present: @escaping @MainActor (NSAlert, @escaping QuitPrompt.Respond) -> Void
    ) {
        self.edits = edits
        self.present = present
        follow()
    }

    private func follow() {
        track(for: self) {
            _ = edits.prompt
        } onChange: { prompt in
            Task { [weak prompt] in prompt?.follow() }
        }
        show()
    }

    private func show() {
        guard !isShowing, let prompt = edits.prompt else { return }
        isShowing = true
        let (alert, choices) = Self.alert(for: prompt)
        present(alert) { [weak self] response in
            guard let self else { return }
            isShowing = false
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            edits.answer(choices.indices.contains(index) ? choices[index] : .cancel)
            // The next one can have waited.
            show()
        }
    }

    /// With the choice of each button.
    static func alert(for prompt: RemoteEditRegistry.Prompt) -> (NSAlert, [RemoteEditRegistry.Choice]) {
        let alert = NSAlert()
        var choices: [RemoteEditRegistry.Choice] = [.cancel]
        switch prompt {
        case .unsent(let names, _):
            alert.messageText =
                names.count == 1
                ? String(localized: "remoteEdit.alert.unsent.title \(VisibleName.isolated(names[0]))", bundle: .module)
                : String(localized: "remoteEdit.alert.unsent.titleOfSeveral \(names.count)", bundle: .module)
            alert.informativeText = String(localized: "remoteEdit.alert.unsent.text", bundle: .module)
            choices = [.upload, .discard, .cancel]
        case .recovered(let name):
            alert.messageText = String(
                localized: "remoteEdit.alert.recovered.title \(VisibleName.isolated(name))", bundle: .module)
            alert.informativeText = String(localized: "remoteEdit.alert.recovered.text", bundle: .module)
            choices = [.upload, .discard, .showLocalCopy]
        case .cannotOpen(let name, let error):
            alert.messageText = String(
                localized: "remoteEdit.alert.cannotOpen.title \(VisibleName.isolated(name))", bundle: .module)
            alert.informativeText =
                error.transferReason ?? String(localized: "remoteEdit.alert.cannotOpen.text", bundle: .module)
        case .notUploaded(let names):
            alert.messageText =
                names.count == 1
                ? String(
                    localized: "remoteEdit.alert.notUploaded.title \(VisibleName.isolated(names[0]))", bundle: .module)
                : String(localized: "remoteEdit.alert.notUploaded.titleOfSeveral \(names.count)", bundle: .module)
            alert.informativeText = String(localized: "remoteEdit.alert.notUploaded.text", bundle: .module)
        case .copyRemoved(let name):
            alert.messageText = String(
                localized: "remoteEdit.alert.copyRemoved.title \(VisibleName.isolated(name))", bundle: .module)
            alert.informativeText = String(localized: "remoteEdit.alert.copyRemoved.text", bundle: .module)
        }
        for choice in choices {
            let button = alert.addButton(withTitle: title(of: choice, isOnly: choices.count == 1))
            if choice == .discard { button.hasDestructiveAction = true }
            if choice == .cancel, choices.count > 1 { button.keyEquivalent = "\u{1b}" }
        }
        return (alert, choices)
    }

    private static func title(of choice: RemoteEditRegistry.Choice, isOnly: Bool) -> String {
        switch choice {
        case .upload: String(localized: "remoteEdit.alert.upload", bundle: .module)
        case .discard: String(localized: "remoteEdit.alert.discard", bundle: .module)
        case .showLocalCopy: String(localized: "remoteEdit.showLocalCopy", bundle: .module)
        case .cancel where isOnly: String(localized: "remoteEdit.alert.ok", bundle: .module)
        case .cancel: String(localized: "remoteEdit.alert.cancel", bundle: .module)
        }
    }
}
