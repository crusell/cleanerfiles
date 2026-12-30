import AppCore
import AppKit
import EngineProtocol
import SwiftUI

/// Puts the prompt that `PromptQueue` has for one main window up as its sheet (ui.md sections 8 and 9.2). It never
/// answers, never activates the app and never makes a window key or main.
///
/// Only conflicts have a sheet. `PromptCoordinator` refuses every request of credentials and trust, whose sheets come
/// with M3-T11.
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
    }

    private struct Sheet {
        let panel: NSPanel
        let parent: NSWindow
        let hosting: NSHostingController<Root>
        /// What had the focus in the parent.
        weak var responder: NSResponder?
        var conflict: Conflict
        var remaining: Int
        /// Changes with the question, so that nothing of an earlier one stays in the view: a tick, the confirmation step
        /// or an answer that was too late.
        var generation = 0
    }

    private struct Root: View {
        let sheet: ConflictSheet
        let generation: Int

        var body: some View { sheet.id(generation) }
    }

    /// What the sheet that is up asks.
    var shown: Conflict? { sheet?.conflict }

    private weak var main: MainWindow?
    private let surroundings: Surroundings
    private var sheet: Sheet?
    private var isDown = false

    init(main: MainWindow, surroundings: Surroundings) {
        self.main = main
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
            _ = wanted()
        } onChange: { presenter in
            Task { [weak presenter] in presenter?.follow() }
        }
        update()
    }

    private func wanted() -> (conflict: Conflict, remaining: Int)? {
        guard let main, let conflicts = main.conflicts,
            case .conflict(let conflict) = main.prompts?.prompt(in: main.model.id)?.content
        else { return nil }
        return (conflict, conflicts.remaining(besides: conflict))
    }

    private func update() {
        guard !isDown else { return }
        let wanted = wanted()
        if var open = sheet {
            if let wanted, wanted.conflict.jobID == open.conflict.jobID, wanted.conflict.itemID == open.conflict.itemID,
                surroundings.isShown(open.parent)
            {
                guard wanted.conflict != open.conflict || wanted.remaining != open.remaining else { return }
                if wanted.conflict != open.conflict { open.generation += 1 }
                (open.conflict, open.remaining) = wanted
                open.hosting.rootView = root(open.conflict, remaining: open.remaining, generation: open.generation)
                sheet = open
                return
            }
            close()
        }
        // A sheet on a window behind another one can take the focus, so such a window waits until it is key.
        guard let wanted, let parent = surroundings.window(), surroundings.isShown(parent),
            !surroundings.hasOtherSheet(parent), surroundings.keyWindow().map({ $0 === parent }) ?? true
        else { return }
        present(wanted.conflict, remaining: wanted.remaining, on: parent)
    }

    private func present(_ conflict: Conflict, remaining: Int, on parent: NSWindow) {
        let hosting = NSHostingController(rootView: root(conflict, remaining: remaining, generation: 0))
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
            panel: panel, parent: parent, hosting: hosting, responder: parent.firstResponder, conflict: conflict,
            remaining: remaining)
        surroundings.begin(panel, parent)
    }

    private func root(_ conflict: Conflict, remaining: Int, generation: Int) -> Root {
        let conflicts = main?.conflicts
        return Root(
            sheet: ConflictSheet(
                conflict: conflict, job: conflicts?.job(of: conflict), remaining: remaining,
                answer: { [weak conflicts] in conflicts?.answer(conflict, with: $0, applyToAll: $1) },
                later: { [weak conflicts] in conflicts?.putAside(conflict.jobID) }),
            generation: generation)
    }

    private func close() {
        guard let open = sheet else { return }
        sheet = nil
        surroundings.end(open.panel, open.parent)
        if let view = open.responder as? NSView, view.window === open.parent, open.parent.firstResponder !== view {
            open.parent.makeFirstResponder(view)
        }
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
