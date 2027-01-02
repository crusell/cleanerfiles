import AppCore
import AppKit
import SwiftUI

/// A screen that has a view. It lives as long as its session, so what it shows outlasts the panel.
@MainActor public protocol TerminalHosting: TerminalScreen {
    var view: NSView { get }
    /// Called when the view gets the keyboard and when it loses it.
    var onFocusChange: (@MainActor (Bool) -> Void)? { get set }
    func clearScrollback()
    /// Shows the field to search what the view has shown.
    func find()
}

/// Who gets a key that is pressed in the terminal.
public enum TerminalKey {
    case terminal, menu
    /// It has been dealt with.
    case done
}

/// Gives the keys to the terminal in it while that has the focus, before the menus get them: all without ⌘, and ⌘K and
/// ⌘F.
final class TerminalContainer: NSView {
    var screen: (any TerminalHosting)?
    var route: @MainActor (NSEvent) -> TerminalKey = { _ in .terminal }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // The field of the search is in the view too.
        guard let screen, event.type == .keyDown, let responder = window?.firstResponder as? NSView,
            responder.isDescendant(of: screen.view)
        else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.characters(byApplyingModifiers: .command)?.lowercased()
        if modifiers == .command, key == "f" {
            screen.find()
            return true
        }
        guard responder === screen.view else { return super.performKeyEquivalent(with: event) }
        switch route(event) {
        case .terminal: break
        case .menu: return super.performKeyEquivalent(with: event)
        case .done: return true
        }
        if !modifiers.contains(.command) {
            screen.view.keyDown(with: event)
        } else if modifiers == .command, key == "k" {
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
    private let route: @MainActor (NSEvent) -> TerminalKey
    private let onFocusChange: @MainActor (Bool) -> Void

    /// `label` is for assistive apps.
    public init(
        _ screen: any TerminalHosting, label: String, hasFocus: Bool,
        route: @escaping @MainActor (NSEvent) -> TerminalKey, onFocusChange: @escaping @MainActor (Bool) -> Void
    ) {
        self.screen = screen
        self.label = label
        self.route = route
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
        (container as? TerminalContainer)?.route = route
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
