import AppCore
import AppKit
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import PaneUI

private let modes: [ViewMode] = [.list, .columns, .icons]

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_InlineRename {
    /// Starts the rename of `item` with Return and returns the editor.
    private func edit(_ item: String, in app: FileCommandApp) async throws -> RenameEditorView {
        await app.select(item)
        app.press(.return)
        try await app.wait { app.editors.first?.field.currentEditor() != nil }
        return try #require(app.editors.first)
    }

    private func type(_ text: String, into editor: RenameEditorView) throws {
        let field = try #require(editor.field.currentEditor() as? NSTextView)
        field.selectAll(nil)
        field.insertText(text, replacementRange: field.selectedRange())
    }

    /// The editor lies over the row of the item.
    private func expect(_ editor: RenameEditorView, over item: String, in app: FileCommandApp) throws {
        let content = app.fileView.content
        #expect(editor.superview === content)
        let row = try #require(app.row(of: item))
        let frame = content.frame(ofRow: row)
        let field = editor.convert(editor.field.frame, to: content)
        #expect(frame.contains(NSPoint(x: field.midX, y: field.midY)), "\(field) is not over row \(row) \(frame)")
        app.window.update()
        let middle = content.convert(NSPoint(x: field.midX, y: field.midY), to: nil)
        let hit = app.window.contentView?.hitTest(middle)
        #expect(hit?.isDescendant(of: editor) == true, "\(String(describing: hit)) lies over the editor")
    }

    @Test("The editor lies over the name of the row, and Return submits one rename", arguments: modes)
    func commit(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try expect(editor, over: "b", in: app)
        #expect(editor.field.stringValue == "b")
        #expect(app.model.keyFocus == .text)

        try type("c", into: editor)
        app.press(.return)
        try await app.wait { app.jobs.specs.count == 1 && app.editors.isEmpty }
        try await app.settle()
        #expect(
            app.jobs.specs.map(\.operation) == [
                .renameBatch(directory: app.location("left"), renames: [RenamePair(from: name("b"), to: name("c"))])
            ])
        #expect(app.model.fileCommands.prompt == nil)
        #expect(app.window.firstResponder === app.fileView.content)
    }

    @Test("The row shows the spinner until the job has ended", arguments: modes)
    func spinner(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try type("c", into: editor)
        app.press(.return)
        try await app.wait { app.jobs.specs.count == 1 }
        try await app.wait { busy("b", in: app) }
        try await app.settle()
        #expect(busy("b", in: app) && !busy("a", in: app))

        app.jobs.finish(try #require(app.jobs.jobIDs.first), in: [app.location("left")])
        try await app.wait { !busy("b", in: app) }
    }

    private func busy(_ item: String, in app: FileCommandApp) -> Bool {
        app.window.update()
        guard let row = app.row(of: item) else { return false }
        if let grid = app.fileView.content as? IconGrid {
            return grid.iconItem(at: row)?.icon.content?.accessory == .renaming
        }
        let table = app.fileView.content as! FileTable
        return (table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ListCellView)?.content?.accessory
            == .renaming
    }

    enum Way: CaseIterable { case escape, otherTab, otherFolder, otherViewMode }

    @Test("Esc and a change of tab, folder or view mode submit nothing", arguments: modes, Way.allCases)
    func cancel(_ mode: ViewMode, _ way: Way) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try type("typed", into: editor)
        switch way {
        case .escape: app.press(.escape)
        case .otherTab: app.model.perform(.newTab)
        case .otherFolder: app.left.navigate(to: app.location("right"))
        case .otherViewMode: app.left.viewMode = mode == .list ? .icons : .list
        }
        try await app.wait { app.editors.isEmpty && app.model.fileCommands.rename == nil }
        try await app.settle()
        #expect(app.jobs.specs.isEmpty)
        #expect(app.model.fileCommands.prompt == nil)
        if way == .escape { #expect(app.window.firstResponder === app.fileView.content) }
    }

    @Test("A refused name keeps the editor, the text and the focus, and says why", arguments: modes, [false, true])
    func refused(_ mode: ViewMode, _ isClick: Bool) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try type("a", into: editor)
        // A click elsewhere first takes the focus from the field.
        if isClick { app.window.makeFirstResponder(app.fileView.content) } else { app.press(.return) }
        try await app.wait {
            labels(in: editor).contains { $0.contains("already exists") } && editor.field.currentEditor() != nil
        }
        try await app.settle()
        #expect(app.editors == [editor])
        #expect(editor.field.stringValue == "a")
        #expect(app.jobs.specs.isEmpty)
    }

    private func labels(in view: NSView) -> [String] {
        guard !view.isHidden else { return [] }
        return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(labels)
    }

    @Test("A click elsewhere commits first and then does what a click does")
    func clickElsewhere() async throws {
        let app = try await FileCommandApp(mode: .icons)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try type("c", into: editor)
        let content = app.fileView.content
        let frame = content.frame(ofRow: try #require(app.row(of: "a")))
        let place = content.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        content.mouseDown(with: mouse(.leftMouseDown, at: place, in: app.window))
        #expect(app.left.selection.names == [name("a")])
        try await app.wait { app.jobs.specs.count == 1 && app.editors.isEmpty }
    }

    @Test("A click into another column does not lose a refused name")
    func clickOtherColumn() async throws {
        let app = try await FileCommandApp(mode: .columns)
        defer { app.close() }
        let editor = try await edit("b", in: app)
        try type("a", into: editor)
        let columns = try #require(app.pane.fileViewController as? ColumnViewController)
        let other = columns.columns[0].list.table
        let frame = other.frame(ofRow: 0)
        let place = other.convert(NSPoint(x: frame.minX + 20, y: frame.midY), to: nil)
        other.mouseDown(with: mouse(.leftMouseDown, at: place, in: app.window))
        try await app.wait {
            labels(in: editor).contains { $0.contains("already exists") } && editor.field.currentEditor() != nil
        }
        try await app.settle()
        #expect(app.editors == [editor])
        #expect(app.left.location == app.location("left"))
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("Rows that come, go or change their order leave the editor on its item", arguments: modes)
    func otherRows(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(["b", "c", "d"], mode: mode)
        defer { app.close() }
        let editor = try await edit("c", in: app)
        try type("typed", into: editor)

        try await app.changeFiles { try await app.files.writeFile(path("left", "a"), Data()) }
        try await app.wait { app.shownNames(app.pane) == ["a", "b", "c", "d"] }
        try await app.settle()
        try expect(editor, over: "c", in: app)

        app.left.sort = AppCore.SortDescriptor(key: .name, ascending: false)
        try await app.wait { app.shownNames(app.pane) == ["d", "c", "b", "a"] }
        try await app.settle()
        try expect(editor, over: "c", in: app)

        try await app.changeFiles { try await app.files.remove(path("left", "d")) }
        try await app.wait { app.shownNames(app.pane) == ["c", "b", "a"] }
        try await app.settle()
        try expect(editor, over: "c", in: app)
        #expect(app.editors == [editor])
        #expect(editor.field.stringValue == "typed" && editor.field.currentEditor() != nil)

        app.press(.return)
        try await app.wait { app.jobs.specs.count == 1 }
        #expect(
            app.jobs.specs.map(\.operation) == [
                .renameBatch(directory: app.location("left"), renames: [RenamePair(from: name("c"), to: name("typed"))])
            ])
    }

    @Test("The editor ends when its item goes")
    func itemGoes() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        _ = try await edit("b", in: app)
        try await app.changeFiles { try await app.files.remove(path("left", "b")) }
        try await app.wait { app.editors.isEmpty && app.model.fileCommands.rename == nil }
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("With both panes on one folder only the pane that started has the editor")
    func twoPanes() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let second = app.content.paneArea.panes[1]
        app.model.panes.second.currentTab.navigate(to: app.location("left"))
        try await app.wait { Set(app.shownNames(second)) == ["a", "b", "folder"] }
        let editor = try await edit("b", in: app)
        try await app.settle()
        #expect(app.editors == [editor])
        #expect(editor.isDescendant(of: app.pane.view))
    }

    @Test("A new folder is renamed once its row is there", arguments: modes)
    func newFolder(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        app.model.perform(.newFolder)
        try await app.wait { app.jobs.specs.count == 1 }
        try await app.changeFiles { try await app.files.createDirectory(path("left", "untitled folder")) }
        app.jobs.finish(try #require(app.jobs.jobIDs.first), in: [app.location("left")])
        try await app.wait { app.editors.first?.field.currentEditor() != nil }
        try await app.settle()
        let editor = try #require(app.editors.first)
        #expect(editor.field.stringValue == "untitled folder")
        try expect(editor, over: "untitled folder", in: app)
    }

    /// The production path from the event of the engine to the panes. The test neither reloads a listing nor sets a
    /// refresh of its own.
    @Test("New Folder, its name and the rename, with the panes refreshed by the ends of the jobs")
    func newFolderJourney() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        app.model.perform(.newFolder)
        try await app.wait { app.jobs.specs.count == 1 }
        try await app.files.createDirectory(path("left", "untitled folder"))
        try await app.settle()
        #expect(app.row(of: "untitled folder") == nil, "Only the end of the job lists the folder again")
        app.jobs.finish(try #require(app.jobs.jobIDs.first), in: [app.location("left")])
        try await app.wait { app.editors.first?.field.currentEditor() != nil }
        #expect(app.left.selection.names == [name("untitled folder")])

        let editor = try #require(app.editors.first)
        try type("reports", into: editor)
        app.press(.return)
        try await app.wait { app.jobs.specs.count == 2 && app.editors.isEmpty }
        #expect(
            app.jobs.specs.last?.operation
                == .renameBatch(
                    directory: app.location("left"),
                    renames: [RenamePair(from: name("untitled folder"), to: name("reports"))]))
        try await app.wait { busy("untitled folder", in: app) }

        try await app.files.rename(path("left", "untitled folder"), to: path("left", "reports"), overwrite: false)
        app.jobs.finish(try #require(app.jobs.jobIDs.first), in: [app.location("left")])
        try await app.wait { app.left.selection.names == [name("reports")] && app.row(of: "reports") != nil }
        try await app.settle()
        #expect(app.row(of: "untitled folder") == nil && !busy("reports", in: app))
        #expect(app.jobs.specs.count == 2 && app.model.fileCommands.prompt == nil)
    }
}
