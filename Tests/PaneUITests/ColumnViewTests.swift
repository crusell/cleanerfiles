import AppCore
import AppKit
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// Two panes, of which the first shows /a/b in columns. /a has the folders b and c and the file x; /a/b has the
/// folder d, which is empty, and the file y.jpg.
@MainActor private final class Columns {
    let files = InMemoryFileSystem(id: .local)
    let content: ContentSplitViewController
    let main: MainWindow
    let window: OffscreenWindow

    var tab: TabModel { main.model.panes.first.currentTab }
    var pane: PaneViewController { content.paneArea.panes[0] }
    var view: ColumnViewController { pane.fileViewController as! ColumnViewController }

    init(size: NSSize = NSSize(width: 1_600, height: 500)) async throws {
        for folder in [["a"], ["a", "b"], ["a", "c"], ["a", "b", "d"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["a", "x"], ["a", "b", "y.jpg"], ["a", "c", "z"]] {
            try await files.writeFile(VFSPath(components: file.map(name)), Data(count: 3))
        }
        main = MainWindows(arguments: [], services: quietServices(files)) { _ in }.window(UUID())
        main.model.panes.first.currentTab.navigate(to: Location(fileSystem: .local, path: path("a", "b")))
        main.model.panes.first.currentTab.viewMode = .columns
        content = ContentSplitViewController(window: main, chrome: NoChrome())
        window = OffscreenWindow(showing: content, size: size)
        await wait { self.shown.map(\.count) == [1, 3, 2] }
        window.makeFirstResponder(view.table)
    }

    func close() { window.close() }

    /// The time limit of the suite ends it.
    func wait(until condition: () -> Bool) async {
        while !condition(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
            window.update()
        }
    }

    func names(_ column: ColumnView) -> [String] { column.list.dataSource.rows.names.map(\.display) }

    var shown: [[String]] { view.columns.map(names) }

    var selected: [[String]] {
        view.columns.map { column in
            column.list.table.selectedRowIndexes.map { column.list.dataSource.entry(at: $0).name.display }
        }
    }

    /// The column whose table has the focus.
    var focus: Int? { view.columns.firstIndex { $0.list.table === window.firstResponder } }

    func press(_ key: TestKey) { window.sendEvent(key.event(in: window)) }

    /// The part of the columns that the pane shows.
    var visible: NSRect { view.scrollView.documentVisibleRect }
}

/// In a pane that is too narrow for the columns, which must stay under the mouse until the second click.
@MainActor private func clickInOtherColumn() async throws {
    let columns = try await Columns(size: NSSize(width: 900, height: 400))
    defer { columns.close() }
    columns.press(.down)
    await columns.wait { columns.view.columns.count == 4 }
    let table = columns.view.columns[1].list.table
    let visible = columns.visible
    #expect(visible.minX > 190, "The column is cut off")
    let point = columns.view.columns[1].convert(NSPoint(x: 185, y: 0), to: nil)
    let row = table.convert(NSPoint(x: 0, y: table.rect(ofRow: 2).midY), to: nil)
    let place = NSPoint(x: point.x, y: row.y)
    click(following: [mouse(.leftMouseUp, at: place, in: columns.window)]) {
        table.mouseDown(with: mouse(.leftMouseDown, at: place, in: columns.window))
    }
    #expect(columns.tab.location.path == path("a"))
    #expect(columns.tab.selection.names == [name("x")])
    #expect(columns.focus == 1)
    await columns.wait { columns.view.columns.count == 2 && !columns.view.preview.isHidden }
    #expect(columns.visible == visible)
    await columns.wait { columns.visible.minX < visible.minX }
    #expect(columns.view.scrollView.documentView?.frame.width == max(570, columns.visible.width))
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ColumnView {
    @Test("There is a table for every folder level, and each shows the way to the next")
    func levels() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        await columns.wait { columns.shown == [["a"], ["b", "c", "x"], ["d", "y.jpg"]] }
        await columns.wait { columns.selected == [["a"], ["b"], []] }
        #expect(columns.focus == 2)
        #expect(columns.view.columns.map(\.frame.width) == [190, 190, 190])
        #expect(columns.view.columns.map(\.frame.minX) == [0, 190, 380])
        #expect(
            columns.view.columns.allSatisfy { $0.list.table.numberOfColumns == 1 && $0.list.table.headerView == nil })
    }

    @Test("A folder that is selected has a column with a listing of its own, and a file has the preview")
    func selecting() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.press(.down)
        await columns.wait { columns.view.columns.count == 4 && columns.view.preview.isHidden }
        #expect(columns.view.columns[3].folder.location.path == path("a", "b", "d"))
        #expect(columns.view.columns[3].folder.listing !== columns.tab.listing)
        #expect(columns.tab.location.path == path("a", "b"))

        columns.press(.down)
        await columns.wait { columns.view.columns.count == 3 && !columns.view.preview.isHidden }
        let preview = columns.view.preview
        #expect(preview.name.stringValue == "y.jpg")
        #expect(preview.details.stringValue.contains("3 bytes"))
        #expect(preview.picture.image != nil)
        #expect(preview.frame.minX == columns.view.columns[2].frame.maxX)
    }

    @Test("→ enters the column of the selected folder, ← goes back to the enclosing one, and the focus follows")
    func sideways() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.press(.left)
        #expect(columns.focus == 1)
        #expect(columns.tab.location.path == path("a"))
        #expect(columns.selected[1] == ["b"])
        #expect(columns.view.columns.count == 3)
        columns.press(.left)
        #expect(columns.focus == 0)
        columns.press(.left)
        #expect(columns.focus == 0)
        #expect(columns.tab.location.path == .root)

        columns.press(.right)
        await columns.wait { columns.selected.prefix(2) == [["a"], ["b"]] && columns.shown.last == ["d", "y.jpg"] }
        #expect(columns.focus == 1)
        columns.press(.right)
        #expect(columns.focus == 2)
        #expect(columns.selected[2] == ["d"])
        columns.press(.down)
        columns.press(.right)
        #expect(columns.focus == 2, "A file has no column")
    }

    @Test("→ enters an empty folder too, and the arrows then do nothing there")
    func emptyFolder() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.press(.down)
        await columns.wait { columns.view.columns.count == 4 }
        columns.press(.right)
        #expect(columns.focus == 3)
        columns.press(.down)
        #expect(columns.tab.selection == Selection())
        columns.press(.left)
        #expect(columns.focus == 2)
        #expect(columns.selected[2] == ["d"])
    }

    @Test("A column that cannot be read says so, and the others stay usable")
    func error() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        // Its row stays, because nobody tells the pane.
        try await columns.files.remove(path("a", "b", "d"))
        columns.press(.down)
        await columns.wait { columns.view.columns.count == 4 && !columns.view.columns[3].message.isHidden }
        #expect(columns.view.columns[3].message.stringValue == "Not found")
        #expect(columns.view.columns.prefix(3).allSatisfy { $0.message.isHidden })
        #expect(columns.selected == [["a"], ["b"], ["d"], []])
        columns.press(.left)
        columns.press(.down)
        await columns.wait { columns.shown.last == ["z"] }
        #expect(columns.selected[1] == ["c"])
        #expect(columns.view.columns.allSatisfy { $0.message.isHidden })
    }

    @Test("List view and back keep the location, the selection and the focus")
    func listAndBack() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.press(.down)
        columns.press(.down)
        let selection = columns.tab.selection
        columns.main.model.perform(.setViewMode(.list))
        await columns.wait { columns.pane.fileViewController is ListViewController }
        let list = try #require(columns.pane.fileViewController as? ListViewController)
        #expect(columns.window.firstResponder === list.table)
        #expect(list.table.selectedRowIndexes == [1])
        #expect(columns.tab.selection == selection)
        columns.main.model.perform(.setViewMode(.columns))
        await columns.wait { columns.pane.fileViewController is ColumnViewController }
        await columns.wait { columns.selected == [["a"], ["b"], ["y.jpg"]] }
        #expect(columns.tab.location.path == path("a", "b"))
        #expect(columns.tab.selection == selection)
        #expect(columns.focus == 2)
        #expect(!columns.view.preview.isHidden)
    }

    @Test("The last columns are in view, also after a column has been added and in a wider pane")
    func scrolling() async throws {
        let columns = try await Columns(size: NSSize(width: 900, height: 400))
        defer { columns.close() }
        let last = { columns.view.columns.last!.frame.maxX }
        #expect(columns.view.scrollView.contentSize.width < last(), "Not all of them fit")
        #expect(columns.visible.maxX == last())
        columns.press(.down)
        await columns.wait { columns.view.columns.count == 4 }
        #expect(columns.visible.maxX == last())
        columns.window.setContentSize(NSSize(width: 1_000, height: 400))
        columns.window.update()
        #expect(columns.visible.maxX == last())
        #expect(columns.view.columns.allSatisfy { $0.frame.height == columns.view.scrollView.contentSize.height })
    }

    @Test("The folder that leads to the next column is in view, however long its own column is")
    func selectedFolderInView() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        for number in 100..<300 {
            try await columns.files.createDirectory(path("a", "c", "\(number)"))
        }
        columns.tab.navigate(to: Location(fileSystem: .local, path: path("a", "c", "299")))
        await columns.wait { columns.view.columns.count == 4 && columns.selected[2] == ["299"] }
        let table = columns.view.columns[2].list.table
        await columns.wait { table.numberOfRows == 201 }
        let row = try #require(table.selectedRowIndexes.first)
        #expect(table.visibleRect.contains(table.rect(ofRow: row)))
    }

    @Test("The divider changes the width of its column and moves the ones after it, down to a least width")
    func divider() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        let column = columns.view.columns[1]
        func drag(to x: CGFloat) {
            func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
                mouse(type, at: column.convert(NSPoint(x: x, y: 50), to: nil), in: columns.window)
            }
            column.divider.mouseDown(with: event(.leftMouseDown, column.frame.width - 1))
            column.divider.mouseDragged(with: event(.leftMouseDragged, x))
            columns.window.update()
        }
        drag(to: 249)
        #expect(columns.view.columns.map(\.frame.width) == [190, 250, 190])
        #expect(columns.view.columns[2].frame.minX == 440)
        #expect(column.list.table.tableColumns[0].width > 200)
        drag(to: 5)
        #expect(columns.view.columns.map(\.frame.width) == [190, 100, 190])
        // The width is the column's, not the folder's of the tab.
        columns.press(.left)
        #expect(columns.view.columns.map(\.frame.width) == [190, 100, 190])
    }

    @Test("The mouse keeps the divider when the columns are scrolled to their end")
    func dividerAtEnd() async throws {
        let columns = try await Columns(size: NSSize(width: 900, height: 400))
        defer { columns.close() }
        let column = columns.view.columns[2]
        let start = column.convert(NSPoint(x: 189, y: 50), to: nil)
        column.divider.mouseDown(with: mouse(.leftMouseDown, at: start, in: columns.window))
        for _ in 0..<5 {
            let point = NSPoint(x: start.x - 10, y: start.y)
            column.divider.mouseDragged(with: mouse(.leftMouseDragged, at: point, in: columns.window))
            columns.window.update()
        }
        #expect(column.frame.width == 180)
    }

    @Test("A selection that VoiceOver makes in another column enters it")
    func selectionWithoutClick() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.view.columns[1].list.table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(columns.tab.location.path == path("a"))
        #expect(columns.tab.selection.names == [name("c")])
        #expect(columns.focus == 1)
        await columns.wait { columns.shown.last == ["z"] }
    }

    @Test("An error after rows have been read is shown below them")
    func errorBelowRows() async throws {
        let files = ListingFileSystem(
            InMemoryFileSystem(id: .local),
            batches: [[Entry(name: name("x"), kind: .file, isHidden: false, backendSpecific: [:])]])
        let tab = TabModel(location: Location(fileSystem: .local, path: .root))
        tab.viewMode = .columns
        let model = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: tab.location)))
        let view = ColumnViewController(tab: tab, window: model)
        let window = OffscreenWindow(showing: view)
        defer { window.close() }
        tab.listing.list(.root, on: files)
        files.release()
        while view.table.numberOfRows == 0, !Task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        let column = view.columns[0]
        window.update()
        #expect(column.message.isHidden)
        #expect(column.list.view.frame.height == column.bounds.height)
        files.fail(VFSError.connectionLost)
        while column.message.isHidden, !Task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        window.update()
        #expect(view.table.numberOfRows == 1)
        #expect(!column.message.stringValue.isEmpty)
        #expect(column.message.frame.minY > column.list.view.frame.maxY)
        #expect(column.message.frame.maxY <= column.bounds.height)
    }

    @Test("Back from a folder elsewhere shows the columns of the old one again, and the focus stays in the file view")
    func elsewhere() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        columns.press(.down)
        columns.press(.down)
        columns.tab.navigate(to: Location(fileSystem: .local, path: path("a", "c")))
        await columns.wait { columns.shown == [["a"], ["b", "c", "x"], ["z"]] }
        #expect(columns.focus == 2)
        columns.main.model.perform(.back)
        await columns.wait { columns.shown == [["a"], ["b", "c", "x"], ["d", "y.jpg"]] }
        #expect(columns.focus == 2)
        await columns.wait { !columns.view.preview.isHidden }
        #expect(columns.view.preview.frame.minX == columns.view.columns[2].frame.maxX)
        #expect(columns.view.preview.frame.width >= 190)
    }

    /// In a process of its own, as the clicks of `Unit_App_ListSelection`.
    @Test("A click in another column makes its folder that of the tab")
    func click() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            try await clickInOtherColumn()
            exit(finished)
        }
    }

    @Test("A folder in a column has an arrow, and one in the list has none")
    func chevron() async throws {
        let columns = try await Columns()
        defer { columns.close() }
        func hasChevron(_ list: ListViewController) -> [Bool?] {
            (0..<list.table.numberOfRows).map {
                (list.table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? ListCellView)?.content?.hasChevron
            }
        }
        #expect(hasChevron(columns.view.columns[2].list) == [true, false])
        columns.tab.viewMode = .list
        await columns.wait { columns.pane.fileViewController is ListViewController }
        let list = try #require(columns.pane.fileViewController as? ListViewController)
        #expect(hasChevron(list) == [false, false])
    }
}
