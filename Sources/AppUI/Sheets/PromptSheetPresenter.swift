import AppCore
import AppKit
import EngineProtocol
import SwiftUI
import VFS

/// Puts the prompt of one window up as its sheet: what `PromptQueue` has for a main window, or the question of a running
/// Test Connection for the Connections window (ui.md sections 7, 8 and 9.2). It never answers, never activates the app
/// and never makes a window key or main.
@MainActor final class PromptSheetPresenter: NSObject {
    /// The state of the windows, which tests replace.
    struct Surroundings {
        /// Asked for when a prompt is there to be shown: the view is not in its window before.
        var window: @MainActor () -> NSWindow?
        var isShown: @MainActor (NSWindow) -> Bool = { $0.isVisible && !$0.isMiniaturized }
        /// Asked only while our sheet is not up.
        var hasOtherSheet: @MainActor (NSWindow) -> Bool = { $0.attachedSheet != nil }
        var keyWindow: @MainActor () -> NSWindow? = { NSApplication.shared.keyWindow }
        var begin: @MainActor (_ sheet: NSWindow, _ parent: NSWindow) -> Void = {
            $1.beginSheet($0, completionHandler: nil)
        }
        var end: @MainActor (_ sheet: NSWindow, _ parent: NSWindow) -> Void = { $1.endSheet($0) }
        /// Puts text on the pasteboard, after a click on a button that says so.
        var copy: @MainActor (String) -> Void = {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString($0, forType: .string)
        }
        /// Times the input guard of the trust sheets.
        var clock: any Clock<Duration> = ContinuousClock()
    }

    /// Where the questions of the window come from, and where the answers go.
    struct Source {
        /// The question to show now. The presenter follows what this reads.
        let question: @MainActor () -> Question?
        let answer: @MainActor (Prompt.ID, PromptAnswer) -> Void
        /// nil where no conflict comes.
        let conflicts: @MainActor () -> ConflictModel?
    }

    /// A prompt that has a sheet.
    struct Question {
        let prompt: Prompt
        /// Only for a conflict: how many others wait.
        var remaining = 0

        fileprivate var conflict: Conflict? {
            if case .conflict(let conflict) = prompt.content { conflict } else { nil }
        }
    }

    private struct Sheet {
        let panel: NSPanel
        let parent: NSWindow
        let hosting: NSHostingController<Root>
        /// What had the focus in the parent.
        weak var responder: NSResponder?
        /// Only a trust sheet has one.
        let inputGuard: InputGuard?
        var question: Question
        /// Changes with the question, so that nothing of an earlier one stays in the view: a tick, the confirmation step
        /// or an answer that was too late.
        var generation = 0
    }

    private struct Root: View {
        enum Content {
            case certificate(CertificateSheet)
            case conflict(ConflictSheet)
            case credential(CredentialSheet)
            case hostKey(HostKeySheet)
            case unencrypted(UnencryptedSheet)
        }

        let content: Content
        let generation: Int

        var body: some View {
            WholePoints {
                switch content {
                case .certificate(let sheet): sheet
                case .conflict(let sheet): sheet
                case .credential(let sheet): sheet
                case .hostKey(let sheet): sheet
                case .unencrypted(let sheet): sheet
                }
            }
            .id(generation)
        }
    }

    /// Rounds the size up. For a sheet of 200.4 points AppKit goes back and forth between 200 and 201 while it opens, and
    /// then ends the app with an exception.
    private struct WholePoints: Layout {
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let size = subviews.first?.sizeThatFits(proposal) ?? .zero
            return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
        }
    }

    /// The conflict that the sheet that is up asks about.
    var shown: Conflict? { sheet?.question.conflict }

    private let source: Source
    private let surroundings: Surroundings
    private var sheet: Sheet?
    private var isDown = false

    init(source: Source, surroundings: Surroundings) {
        self.source = source
        self.surroundings = surroundings
        super.init()
        // What can end the wait of a prompt. No timer.
        for name in [
            NSWindow.didEndSheetNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didDeminiaturizeNotification, NSWindow.didChangeOcclusionStateNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: nil)
        }
        follow()
    }

    /// The window goes. Nothing is answered.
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
            _ = source.question()
        } onChange: { presenter in
            Task { [weak presenter] in presenter?.follow() }
        }
        update()
    }

    private func update() {
        guard !isDown else { return }
        let wanted = source.question()
        if var open = sheet {
            let old = open.question
            if let wanted, wanted.prompt.id == old.prompt.id, surroundings.isShown(open.parent) {
                // Only a conflict is replaced under the same identifier. The content of a request never changes.
                guard wanted.prompt != old.prompt || wanted.remaining != old.remaining else { return }
                if wanted.prompt != old.prompt { open.generation += 1 }
                open.question = wanted
                guard let content = content(for: wanted, inputGuard: open.inputGuard) else { return }
                open.hosting.rootView = Root(content: content, generation: open.generation)
                sheet = open
                return
            }
            close()
        }
        // A sheet on a window behind another one can take the focus, so such a window waits until it is key.
        guard let wanted, let parent = surroundings.window(), surroundings.isShown(parent),
            !surroundings.hasOtherSheet(parent), surroundings.keyWindow().map({ $0 === parent }) ?? true
        else { return }
        present(wanted, on: parent)
    }

    private func present(_ question: Question, on parent: NSWindow) {
        var inputGuard: InputGuard?
        switch question.prompt.content {
        case .request(.hostKey), .request(.certificate), .request(.unencrypted):
            inputGuard = InputGuard(clock: surroundings.clock)
        case .request(.credential), .conflict: break
        }
        guard let content = content(for: question, inputGuard: inputGuard) else { return }
        let hosting = NSHostingController(rootView: Root(content: content, generation: 0))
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
            panel: panel, parent: parent, hosting: hosting, responder: parent.firstResponder, inputGuard: inputGuard,
            question: question)
        surroundings.begin(panel, parent)
        inputGuard?.start()
    }

    /// nil for a prompt without a sheet.
    private func content(for question: Question, inputGuard: InputGuard?) -> Root.Content? {
        let id = question.prompt.id
        let answer: (PromptAnswer) -> Void = { [source] in source.answer(id, $0) }
        switch question.prompt.content {
        case .conflict(let conflict):
            guard let conflicts = source.conflicts() else { return nil }
            return .conflict(
                ConflictSheet(
                    conflict: conflict, job: conflicts.job(of: conflict), remaining: question.remaining,
                    answer: { [weak conflicts] in conflicts?.answer(conflict, with: $0, applyToAll: $1) },
                    later: { [weak conflicts] in conflicts?.putAside(conflict.jobID) }))
        case .request(.credential(let question)):
            return .credential(
                CredentialSheet(
                    content: CredentialSheetContent(question),
                    submit: { secret, token, remember in
                        answer(
                            token.map { .keys(secret, sessionToken: $0, remember: remember) }
                                ?? .credential(secret, remember: remember))
                    }, cancel: { answer(.cancel) }))
        case .request(.hostKey(let request)):
            guard let inputGuard else { return nil }
            return .hostKey(
                HostKeySheet(
                    request: request, inputGuard: inputGuard, copy: surroundings.copy,
                    answer: { answer($0 == .cancel ? .cancel : .hostKey($0)) }))
        case .request(.certificate(let request)):
            guard let inputGuard else { return nil }
            return .certificate(
                CertificateSheet(
                    request: request, inputGuard: inputGuard,
                    answer: { answer($0 == .cancel ? .cancel : .certificate($0)) }))
        case .request(.unencrypted(let connection, let isSaved)):
            guard let inputGuard else { return nil }
            return .unencrypted(
                UnencryptedSheet(
                    content: UnencryptedSheetContent(connection, isSaved: isSaved), inputGuard: inputGuard,
                    answer: { answer($0 ? .connectAnyway : .cancel) }))
        }
    }

    private func close() {
        guard let open = sheet else { return }
        sheet = nil
        surroundings.end(open.panel, open.parent)
        if case .request(.credential(let question)) = open.question.prompt.content { empty(open, of: question) }
        if let view = open.responder as? NSView, view.window === open.parent, open.parent.firstResponder !== view {
            open.parent.makeFirstResponder(view)
        }
    }

    /// AppKit can keep the panel for a while, so what was typed goes now. The same sheet without it takes its place,
    /// because the panel can still be on its way out, and it answers nothing.
    private func empty(_ open: Sheet, of question: CredentialQuestion) {
        open.panel.makeFirstResponder(nil)
        let sheet = CredentialSheet(content: CredentialSheetContent(question), submit: { _, _, _ in }, cancel: {})
        open.hosting.rootView = Root(content: .credential(sheet), generation: open.generation + 1)
        open.hosting.view.layoutSubtreeIfNeeded()
    }
}

@MainActor extension PromptSheetPresenter.Source {
    /// The prompts of a main window.
    init(_ main: MainWindow) {
        self.init(
            question: { [weak main] in
                guard let main, let prompt = main.prompts?.prompt(in: main.model.id) else { return nil }
                switch prompt.content {
                case .conflict(let conflict):
                    return main.conflicts.map {
                        PromptSheetPresenter.Question(prompt: prompt, remaining: $0.remaining(besides: conflict))
                    }
                case .request: return PromptSheetPresenter.Question(prompt: prompt)
                }
            },
            answer: { [weak prompts = main.prompts] in prompts?.answer($0, with: $1) },
            conflicts: { [weak conflicts = main.conflicts] in conflicts })
    }

    /// The questions of a running Test Connection. `ConnectionsModel.close()` ends the test, not the presenter.
    init(_ test: ConnectionTestModel) {
        self.init(
            question: { [weak test] in test?.question.map { PromptSheetPresenter.Question(prompt: $0) } },
            answer: { [weak test] in test?.answer($0, with: $1) }, conflicts: { nil })
    }
}

/// Asks the user to look, once each time a question has no window to appear on.
@MainActor final class PromptAttention {
    private let conflicts: ConflictModel
    private let request: @MainActor () -> Void
    private var isNeeded = false

    init(
        conflicts: ConflictModel,
        request: @escaping @MainActor () -> Void = {
            NSApplication.shared.requestUserAttention(.informationalRequest)
        }
    ) {
        self.conflicts = conflicts
        self.request = request
        follow()
    }

    private func follow() {
        track(for: self) {
            _ = conflicts.needsAttention
        } onChange: { attention in
            Task { [weak attention] in attention?.follow() }
        }
        if conflicts.needsAttention, !isNeeded { request() }
        isNeeded = conflicts.needsAttention
    }
}
