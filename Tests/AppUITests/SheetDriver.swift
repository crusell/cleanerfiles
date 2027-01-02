import AppKit
import SwiftUI
import Testing

/// Drives a sheet in a window that is never ordered in: by key equivalents, by typing and through accessibility.
extension NSWindow {
    /// A panel with a sheet, as large as the sheet wants to be.
    static func neverShown(_ view: some View) -> NSPanel {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = .preferredContentSize
        let panel = NSPanel(contentViewController: hosting)
        panel.styleMask = .titled
        panel.isReleasedWhenClosed = false
        panel.setContentSize(hosting.view.fittingSize)
        return panel
    }

    func press(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        layoutIfNeeded()
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: keyCode)!
        _ = performKeyEquivalent(with: event)
    }

    func pressReturn() { press("\r", keyCode: 36) }
    func pressEscape() { press("\u{1b}", keyCode: 53) }

    var secureField: NSSecureTextField? {
        func find(_ view: NSView) -> NSSecureTextField? {
            view as? NSSecureTextField ?? view.subviews.lazy.compactMap(find).first
        }
        return contentView.flatMap(find)
    }

    var secureFields: [NSSecureTextField] {
        func find(_ view: NSView) -> [NSSecureTextField] {
            (view as? NSSecureTextField).map { [$0] } ?? view.subviews.flatMap(find)
        }
        return contentView.map(find) ?? []
    }

    /// Into the secure field, or the one at `index` in the order of the view.
    func type(_ text: String, field index: Int = 0) throws {
        layoutIfNeeded()
        let fields = secureFields
        try #require(fields.indices.contains(index))
        let field = fields[index]
        #expect(makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    var elements: [AccessibleElement] {
        AccessibleElement.startAssistiveApp()
        layoutIfNeeded()
        return contentView.map { AccessibleElement.all(in: [$0]) } ?? []
    }
}

/// An element as VoiceOver gets it, with its texts. The elements are objects of SwiftUI's own, which do not conform to
/// `NSAccessibilityProtocol` for Swift.
@MainActor struct AccessibleElement {
    private let object: NSObject
    let texts: [String]

    var label: String? { Self.value("accessibilityLabel", of: object) as? String }
    var value: String? { Self.value("accessibilityValue", of: object) as? String }
    var role: NSAccessibility.Role? {
        (Self.value("accessibilityRole", of: object) as? String).map(NSAccessibility.Role.init)
    }

    /// SwiftUI makes its elements only when an assistive app asks for them, so the test process asks itself.
    static func startAssistiveApp() {
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
    }

    /// These and everything in them.
    static func all(in objects: [Any]) -> [AccessibleElement] {
        objects.compactMap { $0 as? NSObject }.flatMap { object in
            let texts = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                .compactMap { value($0, of: object) as? String }
            return [AccessibleElement(object: object, texts: texts)]
                + all(in: value("accessibilityChildren", of: object) as? [Any] ?? [])
        }
    }

    private static func value(_ name: String, of object: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
    }

    /// What a click does, without a mouse. A disabled button does nothing.
    func press() {
        _ = object.perform(NSSelectorFromString("accessibilityPerformPress"))
    }
}

@MainActor extension [AccessibleElement] {
    var texts: [String] { flatMap(\.texts) }

    func hasButton(_ title: String) -> Bool { button(title) != nil }

    func press(button title: String) throws {
        try #require(button(title), "No button \(title)").press()
    }

    private func button(_ title: String) -> AccessibleElement? {
        first { $0.role == .button && $0.texts.contains(title) }
    }
}

/// Long enough for a loaded machine.
@MainActor func wait(
    _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !condition() {
        try #require(ContinuousClock.now < deadline, what, sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(5))
    }
}
