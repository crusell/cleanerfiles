import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

private let modes: [ViewMode] = [.list, .columns, .icons]

/// The order of design-spec.md section 9.1, for files on this Mac.
private let itemIDs = [
    "file.open", "file.openWith", "file.quickLook", "-", "file.copyToOtherPane", "file.moveToOtherPane", "-",
    "file.rename", "file.batchRename", "file.extractHere", "file.duplicate", "-", "edit.copy", "edit.copyPath", "-",
    "file.getInfo", "file.calculateSize", "-",
    "file.share", "-", "file.trashOrDelete",
]
private let emptySpaceIDs = [
    "file.newFolder", "file.newFile", "-", "edit.paste", "-", "view.icons", "view.list", "view.columns",
    "view.sortBy", "-", "server.openTerminalHere",
]

/// The titles of `NoChrome` are the identifiers.
@MainActor private func ids(_ menu: NSMenu) -> [String] {
    menu.items.map { $0.isSeparatorItem ? "-" : $0.title }
}

@MainActor private func expected(_ ids: [String]) -> [String] {
    let real: [String: String] = [
        "view.icons": Command.setViewMode(.icons).id, "view.list": Command.setViewMode(.list).id,
        "view.columns": Command.setViewMode(.columns).id,
        "server.openTerminalHere": Command.openTerminalHere.id,
    ]
    return ids.map { real[$0] ?? $0 }
}

@MainActor private func enabled(_ menu: NSMenu) -> [String] {
    menu.items.filter { !$0.isSeparatorItem && $0.isEnabled }.map(\.title)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ContextMenu {
    /// As a right click on the row of the item, or with nil below the rows.
    private func rightClick(_ item: String?, in app: FileCommandApp, pane: Int = 0) throws -> NSMenu {
        let view = app.fileView(of: app.content.paneArea.panes[pane])
        let content = view.content
        app.window.update()
        let point: NSPoint
        if let item {
            let row = item == ".." ? 0 : try #require(view.dataSource.row(of: name(item)))
            let frame = content.frame(ofRow: row)
            point = NSPoint(x: frame.minX + 30, y: frame.midY)
        } else {
            point = NSPoint(x: content.bounds.minX + 5, y: content.visibleRect.maxY - 3)
        }
        let event = mouse(.rightMouseDown, at: content.convert(point, to: nil), in: app.window)
        return try #require(content.menu(for: event))
    }

    private func selected(_ app: FileCommandApp) -> Set<String> { Set(app.left.selection.names.map(\.display)) }

    @Test("The commands are in the order of the design, for items and for empty space", arguments: modes)
    func order(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        let items = try rightClick("a", in: app)
        #expect(ids(items) == itemIDs)
        #expect(
            enabled(items) == [
                "file.open", "file.quickLook", "file.copyToOtherPane", "file.moveToOtherPane", "file.rename",
                "file.duplicate", "file.getInfo", "file.calculateSize", "file.share", "file.trashOrDelete",
            ])
        #expect(items.items.allSatisfy { $0.keyEquivalent.isEmpty })

        let empty = try rightClick(nil, in: app)
        #expect(ids(empty) == expected(emptySpaceIDs))
        #expect(selected(app).isEmpty)
        let sort = try #require(empty.items.first { $0.title == "view.sortBy" }?.submenu)
        #expect(
            sort.items.map(\.title) == [SortKey.name, .modified, .created, .size, .kind].map { Command.sortBy($0).id })
        #expect(sort.items.map(\.state) == [.on, .off, .off, .off, .off])
        #expect(empty.items.first { $0.title == Command.setViewMode(mode).id }?.state == .on)
    }

    @Test("A right click selects an unselected row and keeps a selection that holds the row", arguments: modes)
    func selection(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        await app.select("a", "b")
        _ = try rightClick("b", in: app)
        #expect(selected(app) == ["a", "b"])
        let menu = try rightClick("folder", in: app)
        #expect(selected(app) == ["folder"])
        #expect(ids(menu) == itemIDs)
    }

    @Test("Open With has the apps by their names, and an app gets the selected files")
    func openWith() async throws {
        let app = try await FileCommandApp(["a.txt", "b.txt"])
        defer { app.close() }
        let opened = Recorder<[String]>()
        app.model.applications = Applications { _ in
            ["Edit", "View"].map { Application(url: URL(filePath: "/Applications/\($0).app"), name: $0) }
        } open: { files, application in
            opened.append([application.name] + files.map(\.lastPathComponent))
        }
        await app.select("a.txt", "b.txt")
        let menu = try rightClick("b.txt", in: app)
        let item = try #require(menu.items.first { $0.title == "file.openWith" })
        #expect(item.isEnabled)
        let apps = try #require(item.submenu)
        #expect(apps.items.map(\.title) == ["Edit", "View"])
        apps.performActionForItem(at: 1)
        #expect(opened.values == [["View", "a.txt", "b.txt"]])
    }

    @Test("Share… opens the picker at the first selected row, with the selected files", arguments: modes)
    func share(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        var shared: [(files: [URL], frame: NSRect)] = []
        app.fileView.showShare = { files, frame, _ in shared.append((files, frame)) }
        app.model.perform(.share)
        #expect(shared.isEmpty, "Nothing is selected")
        await app.select("a", "b")
        app.model.perform(.share)
        #expect(shared.map { $0.files.map(\.lastPathComponent).sorted() } == [["a", "b"]])
        let view = app.fileView
        let row = try #require(view.dataSource.row(of: name("a")))
        #expect(shared.first?.frame == view.content.frame(ofRow: row))
    }

    @Test("A right click makes the pane active")
    func activePane() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let menu = try rightClick("other", in: app, pane: 1)
        #expect(app.model.activePane == .second)
        #expect(enabled(menu).contains("file.trashOrDelete"))
    }

    @Test("On the row .. nothing is selected and only Open is enabled", arguments: [ViewMode.list, .icons])
    func parentRow(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode, parentRow: true)
        defer { app.close() }
        await app.select("a")
        let menu = try rightClick("..", in: app)
        #expect(selected(app).isEmpty)
        #expect(app.model.isAtParentRow(app.left))
        #expect(ids(menu) == itemIDs)
        #expect(enabled(menu) == ["file.open"])
    }

    @Test("An item performs its command on the selection")
    func performing() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let menu = try rightClick("b", in: app)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "file.trashOrDelete"))
        try await app.wait { app.jobs.specs.count == 1 }
        #expect(app.jobs.specs.map(\.operation) == [.trash(targets: [app.location("left", "b")])])
    }

    @Test("⌃↩ asks for the menu at the selected row, or for that of empty space", arguments: modes)
    func keyboard(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        var shown: [(menu: NSMenu, point: NSPoint)] = []
        app.fileView.popUpMenu = { menu, point, _ in shown.append((menu, point)) }
        app.press(.return, .control)
        #expect(shown.map { ids($0.menu) } == [expected(emptySpaceIDs)])

        await app.select("b")
        app.press(.return, .control)
        try #require(shown.count == 2)
        #expect(ids(shown[1].menu) == itemIDs)
        let row = try #require(app.row(of: "b"))
        #expect(app.fileView.content.frame(ofRow: row).contains(shown[1].point))
    }

    @Test("VoiceOver's show-menu action and Control-click open the same menu", arguments: [ViewMode.list, .icons])
    func otherWays(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        var shown: [[String]] = []
        app.fileView.popUpMenu = { menu, _, _ in shown.append(ids(menu)) }
        await app.select("b")
        #expect(app.fileView.content.accessibilityPerformShowMenu())
        let content = app.fileView.content
        let frame = content.frame(ofRow: try #require(app.row(of: "a")))
        let place = content.convert(NSPoint(x: frame.minX + 30, y: frame.midY), to: nil)
        content.mouseDown(with: mouse(.leftMouseDown, at: place, in: app.window, .control))
        #expect(shown == [itemIDs, itemIDs])
        #expect(selected(app) == ["a"])
    }

    @Test("An empty folder, whose state lies over the file view, has the menu of empty space")
    func emptyFolder() async throws {
        let app = try await FileCommandApp([])
        defer { app.close() }
        let event = mouse(.rightMouseDown, at: .zero, in: app.window)
        let menu = try #require(app.pane.container.menu(for: event))
        #expect(ids(menu) == expected(emptySpaceIDs))
    }

    @Test("A right click on a scroller or on the preview is not one on empty space")
    func notEmptySpace() async throws {
        let app = try await FileCommandApp((0..<100).map { "file \($0)" })
        defer { app.close() }
        await app.select("file 1")
        let scrollView = try #require(app.fileView.content.enclosingScrollView)
        scrollView.scrollerStyle = .legacy
        scrollView.tile()
        app.window.update()
        try expectNoMenu(on: try #require(scrollView.verticalScroller), in: app)

        let columns = try await FileCommandApp(mode: .columns)
        defer { columns.close() }
        await columns.select("a")
        let preview = try #require(columns.pane.fileViewController as? ColumnViewController).preview
        try await columns.wait { !preview.isHidden && preview.frame.width > 20 }
        try expectNoMenu(on: preview, in: columns)
    }

    /// `part` has passed the click on.
    private func expectNoMenu(on part: NSView, in app: FileCommandApp) throws {
        let before = selected(app)
        let shown = part.visibleRect.intersection(part.bounds)
        let place = part.convert(NSPoint(x: shown.midX, y: shown.midY), to: nil)
        #expect(app.window.contentView?.hitTest(place)?.isDescendant(of: part) == true)
        #expect(app.pane.container.menu(for: mouse(.rightMouseDown, at: place, in: app.window)) == nil)
        #expect(selected(app) == before)
    }

    @Test("While the results of a search show, the menu has the disabled commands and the items that work")
    func results() async throws {
        let app = try await FileCommandApp(search: ["left/a"])
        defer { app.close() }
        app.left.search(for: "a")
        try await app.wait { app.left.search != nil && app.fileView.dataSource.rowCount == 1 }
        try await app.settle()
        app.fileView.content.selectRows(IndexSet(integer: 0))
        app.fileView.viewSelectionDidChange()
        let frame = app.fileView.content.frame(ofRow: 0)
        let place = app.fileView.content.convert(NSPoint(x: frame.minX + 30, y: frame.midY), to: nil)
        let menu = try #require(
            app.fileView.content.menu(for: mouse(.rightMouseDown, at: place, in: app.window)))
        #expect(ids(menu) == itemIDs)
        #expect(enabled(menu).contains("file.trashOrDelete"))
        #expect(!enabled(menu).contains("file.rename") && !enabled(menu).contains("file.duplicate"))
    }
}
