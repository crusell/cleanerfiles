import AppKit

@testable import PaneUI

/// Keys as the window server describes them.
enum TestKey {
    case up, down, left, right, tab, space, `return`, escape, enter, help, f5
    case text(String)

    var isText: Bool { if case .text = self { true } else { false } }

    private var key: (characters: String, code: UInt16) {
        switch self {
        case .up: ("\u{F700}", 126)
        case .down: ("\u{F701}", 125)
        case .left: ("\u{F702}", 123)
        case .right: ("\u{F703}", 124)
        case .tab: ("\t", 48)
        case .space: (" ", 49)
        case .return: ("\r", 36)
        case .escape: ("\u{1B}", 53)
        case .enter: ("\u{3}", 76)
        case .help: ("\u{F746}", 114)
        case .f5: ("\u{F708}", 96)
        case .text(let text): (text, 0)
        }
    }

    /// `time` is in seconds. Arrow and function keys have the two flags that real ones have.
    @MainActor func event(_ flags: NSEvent.ModifierFlags = [], at time: TimeInterval = 1, in window: NSWindow)
        -> NSEvent
    {
        let isTab = if case .tab = self { true } else { false }
        let characters = isTab && flags.contains(.shift) ? "\u{19}" : key.characters
        let isFunctionKey = characters.unicodeScalars.contains { $0.value >= 0xF700 }
        return NSEvent.keyEvent(
            with: .keyDown, location: .zero,
            modifierFlags: isFunctionKey ? flags.union([.function, .numericPad]) : flags,
            timestamp: time, windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key.code)!
    }
}

extension TestPane {
    /// Sends a key to the first responder, as the application does.
    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = [], at time: TimeInterval = 1) {
        controller.modifierFlags = { flags }
        window.sendEvent(key.event(flags, at: time, in: window))
    }

    /// The row views that draw the ring of the focus row.
    var focusRings: [String] {
        window.update()
        var found: [String] = []
        table.enumerateAvailableRowViews { view, row in
            if (view as? ListRowView)?.isFocusRow == true {
                found.append(controller.dataSource.entry(at: row).name.display)
            }
        }
        return found
    }
}
