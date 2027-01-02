import AppCore
import AppKit
import SwiftUI

/// A screen that has a view. It lives as long as its session, so what it shows outlasts the panel.
@MainActor public protocol TerminalHosting: TerminalScreen {
    var view: NSView { get }
    /// Called when the view gets the keyboard and when it loses it.
    var onFocusChange: (@MainActor (Bool) -> Void)? { get set }
    func clearScrollback()
}

/// Gives the keys to the terminal in it while that has the focus, before the menus get them: all without ⌘, and ⌘K.
final class TerminalContainer: NSView {
    var screen: (any TerminalHosting)?
    /// The chords of Show Terminal, which leave the terminal.
    var isReserved: @MainActor (NSEvent) -> Bool = { _ in false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let screen, event.type == .keyDown, window?.firstResponder === screen.view, !isReserved(event) else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if !modifiers.contains(.command) {
            screen.view.keyDown(with: event)
        } else if modifiers == .command, event.characters(byApplyingModifiers: .command)?.lowercased() == "k" {
            screen.clearScrollback()
        } else {
            return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

/// The screen of a session in SwiftUI.
public struct TerminalRepresentable: NSViewRepresentable {
    private let screen: any TerminalHosting
    private let label: String
    private let hasFocus: Bool
    private let isReserved: @MainActor (NSEvent) -> Bool
    private let onFocusChange: @MainActor (Bool) -> Void

    /// `label` is for assistive apps. The keys that are reserved do not go to the program.
    public init(
        _ screen: any TerminalHosting, label: String, hasFocus: Bool,
        isReserved: @escaping @MainActor (NSEvent) -> Bool, onFocusChange: @escaping @MainActor (Bool) -> Void
    ) {
        self.screen = screen
        self.label = label
        self.isReserved = isReserved
        self.hasFocus = hasFocus
        self.onFocusChange = onFocusChange
    }

    public final class Coordinator {
        fileprivate var shown: NSView?
        fileprivate var hadFocus = false
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> NSView { TerminalContainer() }

    public func updateNSView(_ container: NSView, context: Context) {
        let coordinator = context.coordinator
        let view = screen.view
        view.setAccessibilityLabel(label)
        (container as? TerminalContainer)?.screen = screen
        (container as? TerminalContainer)?.isReserved = isReserved
        if coordinator.shown !== view {
            // The one that leaves says nothing about the focus, which stays in the panel.
            coordinator.shown?.removeFromSuperview()
            coordinator.shown = view
            coordinator.hadFocus = false
            view.frame = container.bounds
            view.autoresizingMask = [.width, .height]
            container.addSubview(view)
        }
        screen.onFocusChange = { [onFocusChange, weak view] in
            if view?.window != nil { onFocusChange($0) }
        }
        if hasFocus, !coordinator.hadFocus {
            // The panel can be on its way onto the screen.
            Task { [weak view] in view?.window?.makeFirstResponder(view) }
        }
        coordinator.hadFocus = hasFocus
    }

    public static func dismantleNSView(_ container: NSView, coordinator: Coordinator) {
        coordinator.shown?.removeFromSuperview()
    }
}
