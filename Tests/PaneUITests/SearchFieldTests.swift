import AppCore
import AppKit
import Synchronization
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// A search field that is first responder in a window off the screen, and what it has reported.
@MainActor private final class TestField {
    let field = SearchField(placeholder: "Search here", identifier: "test.search")
    let window: OffscreenWindow
    private(set) var texts: [String] = []
    private(set) var events: [String] = []

    init() {
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        field.frame = NSRect(x: 10, y: 10, width: 200, height: 30)
        controller.view.addSubview(field)
        window = OffscreenWindow(showing: controller, size: NSSize(width: 300, height: 60))
        field.onText = { [unowned self] in texts.append($0) }
        field.onSubmit = { [unowned self] in events.append("submit") }
        field.onCancel = { [unowned self] in events.append("cancel") }
        field.onMoveDown = { [unowned self] in events.append("down") }
        window.makeFirstResponder(field)
    }

    var editor: NSTextView? { field.currentEditor() as? NSTextView }

    func type(_ text: String) {
        editor?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func press(_ key: TestKey) {
        window.sendEvent(key.event(in: window))
    }

    func close() {
        window.close()
    }
}

private func result(_ components: [Data]) throws -> (entry: Entry, path: VFSPath) {
    let path = try VFSPath(components: components.map { FileName(raw: $0) })
    let entry = Entry(name: FileName(raw: components.last!), kind: .file, isHidden: false, backendSpecific: [:])
    return (entry.result(at: path), path)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SearchField {
    @Test("The field is labelled by its placeholder")
    func labels() {
        let test = TestField()
        defer { test.close() }
        #expect(test.field.placeholderString == "Search here")
        #expect(test.field.accessibilityLabel() == "Search here")
        #expect(test.field.accessibilityIdentifier() == "test.search")
    }

    @Test("Every change that is typed is reported at once, and the clear button too")
    func text() throws {
        let test = TestField()
        defer { test.close() }
        test.type("a")
        #expect(test.texts == ["a"])
        test.type("b")
        #expect(test.texts == ["a", "ab"])

        let cell = try #require(test.field.cell as? NSSearchFieldCell)
        let button = try #require(cell.cancelButtonCell)
        // What a click sends. `performClick` would stop the run loop of the test runner (see `click(following:)`).
        let action = try #require(button.action)
        func clear() {
            #expect(NSApplication.shared.sendAction(action, to: button.target, from: button))
        }
        clear()
        #expect(test.field.stringValue == "")
        #expect(test.texts == ["a", "ab", ""])

        // Also when the focus is elsewhere, where no edit reports the change.
        test.type("c")
        test.window.makeFirstResponder(nil)
        clear()
        #expect(test.texts == ["a", "ab", "", "c", ""])
    }

    @Test("Return, Esc and ↓ are reported and change no text")
    func keys() {
        let test = TestField()
        defer { test.close() }
        test.type("a")
        test.press(.return)
        test.press(.down)
        test.press(.escape)
        #expect(test.events == ["submit", "down", "cancel"])
        #expect(test.field.stringValue == "a")
        #expect(test.texts == ["a"])
    }

    @Test("During composition the keys belong to the input method")
    func markedText() throws {
        let test = TestField()
        defer { test.close() }
        let editor = try #require(test.editor)
        editor.setMarkedText(
            "k", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        for command in [
            #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)),
            #selector(NSResponder.moveDown(_:)),
        ] {
            #expect(!test.field.control(test.field, textView: editor, doCommandBy: command))
        }
        #expect(test.events == [])
    }

    @Test("A text that is shown is not reported, and the same text leaves the edit as it is")
    func show() throws {
        let test = TestField()
        defer { test.close() }
        test.type("abc")
        let editor = try #require(test.editor)
        editor.selectedRange = NSRange(location: 1, length: 1)
        test.field.show("abc")
        #expect(test.editor === editor)
        #expect(editor.selectedRange == NSRange(location: 1, length: 1))

        test.field.show("xy")
        #expect(test.field.stringValue == "xy")
        #expect(test.texts == ["abc"])
        test.field.show("")
        #expect(test.field.stringValue == "")
        #expect(test.texts == ["abc"])
        // What is typed after that is reported, also when it was reported before.
        test.type("abc")
        #expect(test.texts == ["abc", "abc"])
    }

    @Test("The Path column shows the folder of a result")
    func pathColumn() throws {
        let field = ColumnSpec.Field.path
        #expect(field.identifier.rawValue == "path")
        #expect(field.title == "Path")
        #expect(field.defaultWidth == 260)
        #expect(field.sortKey == nil)
        #expect(field.alignment == .natural)

        let text = ListText()
        let nested = try result([Data("a".utf8), Data("b".utf8), Data("c".utf8)])
        #expect(text.text(for: .path, of: nested.entry) == "/a/b")
        #expect(text.text(for: .path, of: try result([Data("a".utf8)]).entry) == "/")
        let ordinary = Entry(name: FileName(raw: Data("a".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
        #expect(text.text(for: .path, of: ordinary) == "—")
        #expect(text.text(for: .path, of: ordinary.result(at: .root)) == "—")
    }

    @Test("The icon of a result is read from its own folder")
    func icon() async throws {
        let asked = Mutex<[Data]>([])
        let icons = LocalIcons { url in
            url.withUnsafeFileSystemRepresentation { bytes in
                if let bytes {
                    asked.withLock { $0.append(Data(bytes: bytes, count: strlen(bytes))) }
                }
            }
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let found = try result([Data("real".utf8), Data([0x66, 0xFF])])
        let folder = try VFSPath.root.appending("searched")
        await withCheckedContinuation { continuation in
            icons.load(
                [found.entry], in: folder, for: .init(size: 16, scale: 1, appearance: .aqua)
            ) { _ in continuation.resume() }
        }
        #expect(asked.withLock { $0 } == [Data("/real/".utf8) + Data([0x66, 0xFF])])
    }
}
