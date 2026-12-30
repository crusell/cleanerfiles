import AppCore
import AppKit

/// Shows the question of `QuitGate` as an alert that does not block the main actor, so that events go on arriving and
/// the number of jobs follows.
@MainActor final class QuitPrompt {
    typealias Respond = @MainActor (NSApplication.ModalResponse) -> Void

    private let gate: QuitGate
    private let present: @MainActor (NSAlert, @escaping Respond) -> Void
    private let close: @MainActor (NSAlert) -> Void
    /// While it is up.
    private var alert: NSAlert?

    convenience init(gate: QuitGate) {
        let presenter = AlertPresenter()
        self.init(gate: gate, present: presenter.present, close: presenter.close)
    }

    init(
        gate: QuitGate, present: @escaping @MainActor (NSAlert, @escaping Respond) -> Void,
        close: @escaping @MainActor (NSAlert) -> Void
    ) {
        self.gate = gate
        self.present = present
        self.close = close
        follow()
    }

    private func follow() {
        track(for: self) {
            _ = gate.question
        } onChange: { prompt in
            Task { [weak prompt] in prompt?.follow() }
        }
        update()
    }

    private func update() {
        guard let question = gate.question else {
            if let alert {
                self.alert = nil
                close(alert)
            }
            return
        }
        let title =
            question.activeJobs == 0
            ? String(localized: "quit.title.finished", bundle: .module)
            : String(localized: "quit.title \(question.activeJobs)", bundle: .module)
        if let alert {
            alert.messageText = title
            alert.layout()
            return
        }
        let alert = Self.makeAlert(title)
        self.alert = alert
        present(alert) { [weak self, weak alert] response in
            // Not from an alert that the app has closed itself.
            guard let self, let alert, self.alert === alert else { return }
            self.alert = nil
            switch response {
            case .alertFirstButtonReturn: gate.choose(.whenTransfersFinish)
            case .alertSecondButtonReturn: gate.choose(.now)
            default: gate.choose(.cancel)
            }
        }
    }

    private static func makeAlert(_ title: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = String(localized: "quit.text", bundle: .module)
        alert.addButton(withTitle: String(localized: "quit.whenFinished", bundle: .module))
        alert.addButton(withTitle: String(localized: "quit.now", bundle: .module))
        alert.addButton(withTitle: String(localized: "quit.cancel", bundle: .module)).keyEquivalent = "\u{1b}"
        return alert
    }
}

/// Puts the alert up as a sheet of the front window, or as a window of its own when there is none that shows.
@MainActor private final class AlertPresenter: NSObject {
    private var respond: QuitPrompt.Respond?

    func present(_ alert: NSAlert, respond: @escaping QuitPrompt.Respond) {
        NSApplication.shared.activate()
        let front = NSApplication.shared.orderedWindows.first {
            $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil
        }
        if let front {
            alert.beginSheetModal(for: front) { respond($0) }
            return
        }
        self.respond = respond
        for (index, button) in alert.buttons.enumerated() {
            button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
            button.target = self
            button.action = #selector(pressed)
        }
        alert.layout()
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    func close(_ alert: NSAlert) {
        if let parent = alert.window.sheetParent {
            parent.endSheet(alert.window, returnCode: .abort)
        } else {
            alert.window.orderOut(nil)
        }
    }

    @objc private func pressed(_ button: NSButton) {
        button.window?.orderOut(nil)
        respond?(NSApplication.ModalResponse(rawValue: button.tag))
    }
}
