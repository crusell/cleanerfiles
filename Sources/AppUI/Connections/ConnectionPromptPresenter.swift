import AppCore
import AppKit
import EngineProtocol
import SwiftUI

/// Puts the questions of a running Test Connection up as sheets of the Connections window, by the rules of
/// `PromptSheetPresenter`: it never answers, never activates the app and never makes a window key or main.
@MainActor final class ConnectionPromptPresenter: NSObject {
    private struct Sheet {
        let question: Prompt
        let panel: NSPanel
        let parent: NSWindow
        let hosting: NSHostingController<AnyView>
        /// What had the focus in the parent.
        weak var responder: NSResponder?
    }

    private let test: ConnectionTestModel
    private let surroundings: PromptSheetPresenter.Surroundings
    private var sheet: Sheet?
    private var isDown = false

    init(test: ConnectionTestModel, surroundings: PromptSheetPresenter.Surroundings) {
        self.test = test
        self.surroundings = surroundings
        super.init()
        // What can end the wait of a question. No timer.
        for name in [
            NSWindow.didEndSheetNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: nil)
        }
        follow()
    }

    /// The window goes. Nothing is answered here: `ConnectionsModel.close()` ends the test.
    func takeDown() {
        isDown = true
        NotificationCenter.default.removeObserver(self)
        close()
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === surroundings.window() else { return }
        // In the next turn, when AppKit has finished what it tells of.
        Task { [weak self] in self?.update() }
    }

    private func follow() {
        guard !isDown else { return }
        track(for: self) {
            _ = test.question
        } onChange: { presenter in
            Task { [weak presenter] in presenter?.follow() }
        }
        update()
    }

    private func update() {
        guard !isDown else { return }
        let question = test.question
        if let open = sheet {
            // The content of a request never changes.
            if question?.id == open.question.id, surroundings.isShown(open.parent) { return }
            close()
        }
        // A sheet on a window behind another one can take the focus, so such a window waits until it is key.
        guard let question, let parent = surroundings.window(), surroundings.isShown(parent),
            !surroundings.hasOtherSheet(parent), surroundings.keyWindow().map({ $0 === parent }) ?? true
        else { return }
        present(question, on: parent)
    }

    private func present(_ question: Prompt, on parent: NSWindow) {
        let id = question.id
        let answer: (PromptAnswer) -> Void = { [weak test] in test?.answer(id, with: $0) }
        var inputGuard: InputGuard?
        let content: AnyView
        switch question.content {
        case .request(.credential(let credential)):
            content = AnyView(
                CredentialSheet(
                    content: CredentialSheetContent(credential),
                    submit: { answer(.credential($0, remember: $1)) }, cancel: { answer(.cancel) }))
        case .request(.hostKey(let request)):
            let newGuard = InputGuard(clock: surroundings.clock)
            inputGuard = newGuard
            content = AnyView(
                HostKeySheet(
                    request: request, inputGuard: newGuard, copy: surroundings.copy,
                    answer: { answer($0 == .cancel ? .cancel : .hostKey($0)) }))
        // `ConnectionTestModel` has neither.
        case .request(.certificate), .conflict: return
        }
        let hosting = NSHostingController(rootView: content)
        hosting.sizingOptions = .preferredContentSize
        // A panel cannot be main, so neither the alert of a quit nor the hiding of the windows takes it for a window.
        let panel = NSPanel(contentViewController: hosting)
        panel.styleMask = .titled
        panel.isReleasedWhenClosed = false
        panel.preventsApplicationTerminationWhenModal = false
        panel.hidesOnDeactivate = false
        // Before it opens: the view reports its size only once it has been laid out, and the sheet would start as a sliver.
        panel.setContentSize(hosting.view.fittingSize)
        sheet = Sheet(
            question: question, panel: panel, parent: parent, hosting: hosting, responder: parent.firstResponder)
        surroundings.begin(panel, parent)
        inputGuard?.start()
    }

    private func close() {
        guard let open = sheet else { return }
        sheet = nil
        surroundings.end(open.panel, open.parent)
        if case .request(.credential(let question)) = open.question.content { empty(open, of: question) }
        if let view = open.responder as? NSView, view.window === open.parent, open.parent.firstResponder !== view {
            open.parent.makeFirstResponder(view)
        }
    }

    /// AppKit can keep the panel for a while, so what was typed goes now. The same sheet without it takes its place,
    /// because the panel can still be on its way out, and it answers nothing.
    private func empty(_ open: Sheet, of question: CredentialQuestion) {
        open.panel.makeFirstResponder(nil)
        let sheet = CredentialSheet(content: CredentialSheetContent(question), submit: { _, _ in }, cancel: {})
        // The identity makes its state a new one.
        open.hosting.rootView = AnyView(sheet.id("emptied"))
        open.hosting.view.layoutSubtreeIfNeeded()
    }
}
