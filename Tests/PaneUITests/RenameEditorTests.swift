import AppKit
import Foundation
import TestSupport
import Testing

@testable import PaneUI

/// A window with a rename editor over a row's name, and a second view that can take the focus.
@MainActor
private final class Bench {
    let editor: RenameEditorView
    let other = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
    let window: OffscreenWindow
    var committed: [String] = []
    var cancels = 0

    init(_ name: String = "a.txt", isFolder: Bool = false) {
        editor = RenameEditorView(name: name, isFolder: isFolder, font: .systemFont(ofSize: 13), alignment: .natural)
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        editor.frame = NSRect(x: 20, y: 200, width: 200, height: editor.intrinsicContentSize.height)
        controller.view.addSubview(editor)
        controller.view.addSubview(other)
        window = OffscreenWindow(showing: controller, size: NSSize(width: 400, height: 300))
        editor.onCommit = { [unowned self] in committed.append($0) }
        editor.onCancel = { [unowned self] in cancels += 1 }
    }

    var fieldEditor: NSTextView? { editor.field.currentEditor() as? NSTextView }
    var isFocused: Bool { fieldEditor != nil && window.firstResponder === fieldEditor }

    var selected: String? {
        fieldEditor.map { ($0.string as NSString).substring(with: $0.selectedRange()) }
    }

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        window.sendEvent(key.event(flags, in: window))
    }

    func type(_ text: String) {
        fieldEditor?.insertText(text, replacementRange: fieldEditor!.selectedRange())
    }

    /// Every label and value that accessibility clients can reach.
    var spoken: [String] {
        func walk(_ element: Any) -> [String] {
            guard let element = element as? any NSAccessibilityProtocol else { return [] }
            let own = [element.accessibilityLabel(), element.accessibilityValue() as? String].compactMap { $0 }
            return own + (element.accessibilityChildren() ?? []).flatMap(walk)
        }
        window.update()
        return walk(editor)
    }
}

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_RenameEditor {
    @Test(
        "The name without its extension is selected",
        arguments: [
            ("a.txt", false, "a"), ("a.tar.gz", false, "a.tar"), (".zshrc", false, ".zshrc"), ("name", false, "name"),
            ("a.b", true, "a.b"), ("é😀.txt", false, "é😀"),
        ])
    func selection(name: String, isFolder: Bool, expected: String) {
        let bench = Bench(name, isFolder: isFolder)
        defer { bench.window.close() }
        bench.editor.beginEditing()
        #expect(bench.isFocused)
        #expect(bench.editor.field.stringValue == name)
        #expect(bench.selected == expected)
    }

    @Test("Return commits once, and losing the focus afterwards commits nothing more")
    func returnCommits() {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        bench.type("b")
        bench.press(.return)
        bench.press(.return)
        bench.window.makeFirstResponder(bench.other)
        #expect(bench.committed == ["b.txt"])
        #expect(bench.cancels == 0)
    }

    @Test("Esc cancels and commits nothing, also when the view is removed afterwards")
    func escapeCancels() {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        bench.type("b")
        bench.press(.escape)
        bench.press(.escape)
        bench.window.makeFirstResponder(nil)
        bench.editor.removeFromSuperview()
        #expect(bench.cancels == 1)
        #expect(bench.committed.isEmpty)
    }

    @Test("Losing the focus commits once, with or without an edit", arguments: [false, true])
    func focusLossCommits(edit: Bool) {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        if edit { bench.type("b") }
        bench.window.makeFirstResponder(bench.other)
        bench.window.makeFirstResponder(nil)
        #expect(bench.committed == [edit ? "b.txt" : "a.txt"])
    }

    @Test("stop() commits nothing")
    func stop() {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        bench.type("b")
        bench.editor.stop()
        bench.press(.return)
        bench.window.makeFirstResponder(bench.other)
        bench.editor.removeFromSuperview()
        #expect(bench.committed.isEmpty)
        #expect(bench.cancels == 0)
    }

    @Test("While text is marked, Return and Esc belong to the input method")
    func markedText() throws {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        let fieldEditor = try #require(bench.fieldEditor)
        fieldEditor.setMarkedText(
            "ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: fieldEditor.selectedRange())
        #expect(fieldEditor.hasMarkedText())
        fieldEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        fieldEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(bench.committed.isEmpty)
        #expect(bench.cancels == 0)
        #expect(bench.isFocused)
    }

    @Test("A reason keeps the text, shows under the field and takes the focus back")
    func problem() async {
        let bench = Bench()
        defer { bench.window.close() }
        let height = bench.editor.frame.height
        let top = bench.editor.frame.maxY
        bench.editor.onCommit = { [unowned bench] in
            bench.committed.append($0)
            bench.editor.show(problem: "Choose another name.")
        }
        bench.editor.beginEditing()
        bench.type("b")
        bench.press(.return)
        #expect(bench.isFocused)
        #expect(bench.editor.field.stringValue == "b.txt")
        #expect(bench.spoken.contains("Choose another name."))
        #expect(bench.editor.frame.height > height)
        #expect(bench.editor.frame.maxY == top)

        // A click elsewhere that is refused: the editor takes the focus back.
        bench.window.makeFirstResponder(bench.other)
        await updated()
        #expect(bench.isFocused)
        #expect(bench.committed == ["b.txt", "b.txt"])

        bench.editor.show(problem: nil)
        #expect(!bench.spoken.contains("Choose another name."))
        #expect(bench.editor.frame.height == height)
        bench.press(.escape)
        #expect(bench.cancels == 1)
    }

    @Test("A reason that comes after the focus has gone takes it back")
    func lateProblem() {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        bench.window.makeFirstResponder(bench.other)
        bench.editor.show(problem: "Enter a name.")
        #expect(bench.isFocused)
        bench.press(.return)
        #expect(bench.committed == ["a.txt", "a.txt"])
    }

    @Test("The field has a label with the old name, and the symbol of a reason is not all that tells it")
    func accessibility() {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        #expect(bench.editor.field.accessibilityLabel() == "Name of “a.txt”")
        #expect(bench.spoken.contains("Name of “a.txt”"))
        bench.editor.show(problem: "Enter a name.")
        #expect(bench.spoken.contains("Enter a name."))
    }

    @Test("A line break, pasted or typed, does not get into the name")
    func lineBreaks() throws {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        bench.type("b\nc")
        // A pasteboard of its own: the clipboard is the user's.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("d\r\ne\u{2028}f", forType: .string)
        #expect(try #require(bench.fieldEditor).readSelection(from: pasteboard))
        #expect(bench.editor.field.stringValue.rangeOfCharacter(from: .newlines) == nil)
        bench.fieldEditor?.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        #expect(bench.committed.count == 1)
        #expect(bench.committed.first?.rangeOfCharacter(from: .newlines) == nil)
    }

    @Test("⌘⌫, ⌘← and ⌘Z edit the text, before a menu can take them")
    func editingKeys() throws {
        let bench = Bench()
        defer { bench.window.close() }
        bench.editor.beginEditing()
        let fieldEditor = try #require(bench.fieldEditor)
        func press(_ characters: String, code: UInt16) -> Bool {
            bench.window.performKeyEquivalent(
                with: NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
                    windowNumber: bench.window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
        }
        fieldEditor.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(press("\u{7F}", code: 51))
        #expect(fieldEditor.string == ".txt")
        #expect(press("z", code: 6))
        #expect(fieldEditor.string == "a.txt")
        #expect(press("\u{F702}", code: 123))
        #expect(fieldEditor.selectedRange() == NSRange(location: 0, length: 0))
        #expect(bench.committed.isEmpty)
    }

    /// The file view behind the editor has an undo of its own, and the Edit menu asks from the focus up.
    @Test("Undo and Redo of the Edit menu are those of the text")
    func undoFromTheMenu() throws {
        final class FileViewBehind: NSView {
            var count = 0
            @objc func undo(_ sender: Any?) { count += 1 }
        }
        let bench = Bench()
        defer { bench.window.close() }
        let behind = FileViewBehind(frame: bench.window.contentView!.bounds)
        bench.window.contentView?.addSubview(behind)
        behind.addSubview(bench.editor)
        bench.editor.beginEditing()
        let fieldEditor = try #require(bench.fieldEditor)
        let (undo, redo) = (#selector(RenameEditorView.undo), #selector(RenameEditorView.redo))
        let item = NSMenuItem(title: "Undo Move of 3 Items", action: undo, keyEquivalent: "")
        #expect(!bench.editor.validateMenuItem(item))
        #expect(item.title == "Undo")

        bench.type("b")
        #expect(fieldEditor.string == "b.txt")
        #expect(bench.editor.validateMenuItem(item))
        #expect(fieldEditor.tryToPerform(undo, with: nil))
        #expect(fieldEditor.string == "a.txt")
        #expect(fieldEditor.tryToPerform(redo, with: nil))
        #expect(fieldEditor.string == "b.txt")
        #expect(behind.count == 0)
    }

    @Test("The texts of the reasons are in the catalogue")
    func reasons() throws {
        let file = URL(filePath: #filePath).appending(path: "../../../Sources/PaneUI/Resources/Localizable.xcstrings")
            .standardizedFileURL
        let catalog = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        for reason in ["empty", "slash", "null", "exists", "notAllowed"] {
            #expect(strings["rename.problem." + reason] != nil)
        }
    }
}
