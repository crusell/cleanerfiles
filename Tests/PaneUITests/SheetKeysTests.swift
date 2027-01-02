import AppCore
import AppKit
import EngineProtocol
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// The file view keeps the focus of its window while a sheet has the keyboard (ui.md section 3.3).
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_SheetKeys {
    /// Nothing of it is seen: AppKit puts a sheet on a screen wherever its window is.
    private func sheet() -> (window: NSWindow, field: NSTextField) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 100, height: 22))
        window.contentView?.addSubview(field)
        return (window, field)
    }

    @Test("The model knows of every sheet of the window, also of one that waits for another")
    func flag() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        #expect(!app.model.hasSheet)
        let (first, second) = (sheet().window, sheet().window)
        app.window.beginSheet(first, completionHandler: nil)
        app.window.beginSheet(second, completionHandler: nil)
        #expect(app.model.hasSheet)
        app.window.endSheet(first)
        try await app.wait { app.window.attachedSheet === second }
        try await app.settle()
        #expect(app.model.hasSheet)
        app.window.endSheet(second)
        try await app.wait { !app.model.hasSheet }
        #expect(app.window.attachedSheet == nil)
    }

    /// AppKit looks for the target of a menu item in the main window too, when the sheet has none.
    @Test("An Edit action does not reach the files behind a sheet", arguments: [ViewMode.list, .icons])
    func editActions(mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        await app.select("a")
        let delete = NSSelectorFromString("delete:")
        let content = app.fileView.content
        let validator = try #require(content as? any NSUserInterfaceValidations)
        func isEnabled() -> Bool {
            validator.validateUserInterfaceItem(NSMenuItem(title: "", action: delete, keyEquivalent: ""))
        }
        #expect(isEnabled())
        #expect(app.model.keyFocus == .fileView && app.model.menuState(of: .trashOrDelete).isEnabled)

        let (sheet, _) = sheet()
        app.window.beginSheet(sheet, completionHandler: nil)
        #expect(app.model.keyFocus == .fileView)
        #expect(!app.model.menuState(of: .trashOrDelete).isEnabled)
        #expect(!isEnabled())
        content.tryToPerform(delete, with: nil)
        try await app.settle()
        #expect(app.jobs.specs.isEmpty)

        app.window.endSheet(sheet)
        try await app.wait { isEnabled() }

        // The command palette has the keyboard too.
        app.model.hasPalette = true
        #expect(!isEnabled())
        content.tryToPerform(delete, with: nil)
        try await app.settle()
        #expect(app.jobs.specs.isEmpty)
        app.model.hasPalette = false
        #expect(isEnabled())
        content.tryToPerform(delete, with: nil)
        try await app.wait { app.jobs.specs.count == 1 }
        #expect(app.jobs.specs.map(\.operation) == [.trash(targets: [app.location("left", "a")])])
    }

    @Test("The Edit actions still work in a text field of the sheet")
    func textInTheSheet() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        await app.select("a")
        let (sheet, field) = sheet()
        app.window.beginSheet(sheet, completionHandler: nil)
        defer { app.window.endSheet(sheet) }
        field.stringValue = "secret"
        sheet.makeFirstResponder(field)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.allowsUndo = true
        for action in ["selectAll:", "cut:", "copy:", "delete:", "paste:"] {
            #expect(editor.responds(to: NSSelectorFromString(action)), "\(action)")
        }
        editor.selectAll(nil)
        for action in ["selectAll:", "cut:", "copy:"] {
            let item = NSMenuItem(title: "", action: NSSelectorFromString(action), keyEquivalent: "")
            #expect(editor.validateUserInterfaceItem(item), "\(action)")
        }
        #expect(editor.tryToPerform(NSSelectorFromString("delete:"), with: nil))
        #expect(field.stringValue == "")
        #expect(editor.undoManager?.canUndo == true)
        editor.undoManager?.undo()
        #expect(field.stringValue == "secret")
        #expect(app.jobs.specs.isEmpty)
    }
}
