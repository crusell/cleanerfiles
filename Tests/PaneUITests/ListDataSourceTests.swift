import AppCore
import AppKit
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import PaneUI

private typealias Sort = AppCore.SortDescriptor  // Foundation has one too

func name(_ display: String) -> FileName {
    FileName(raw: Data(display.utf8))
}

func path(_ components: String...) -> VFSPath {
    try! VFSPath(components: components.map(name))
}

private func names(_ displays: [String]) -> Set<FileName> {
    Set(displays.map(name))
}

private func file(_ display: String, size: UInt64 = 1, isHidden: Bool = false) -> Entry {
    Entry(name: name(display), kind: .file, size: size, isHidden: isHidden, backendSpecific: [:])
}

private func batch(_ prefix: String, _ numbers: Range<Int>) -> [Entry] {
    numbers.map { file(prefix + String(format: "%05d", $0)) }
}

private func folder(_ display: String) -> Entry {
    Entry(name: name(display), kind: .directory, isHidden: false, backendSpecific: [:])
}

private func location(_ components: String...) throws -> Location {
    Location(fileSystem: .local, path: try VFSPath(components: components.map(name)))
}

extension ListingRows {
    var names: [FileName] { order.map { entries[Int($0)].name } }
    fileprivate var displays: [String] { names.map(\.display) }
}

final class CountingTable: FileTable {
    private(set) var reloads = 0

    override func reloadData() {
        reloads += 1
        super.reloadData()
    }
}

/// The view modes in which selecting, typing and the keys work alike.
let fileViewModes: [ViewMode] = [.list, .columns]

/// A list view, or a column view, in an off-screen window that follows a real `ListingModel`. Checks after every update that the view has
/// the rows of that update and shows them.
@MainActor
final class TestPane {
    let clock = ManualClock()
    let tab: TabModel
    let model: WindowModel
    let window: OffscreenWindow
    private var list: ListViewController?
    let columnView: ColumnViewController?
    /// The list, or the column of the tab's folder.
    var controller: ListViewController! { columnView?.table.dataSource as? ListViewController ?? list }
    private let listTable = CountingTable()
    var table: FileTable { columnView?.table ?? listTable }
    var reloads: Int { listTable.reloads }
    private(set) var applied: [ListingUpdate] = []
    var checksUpdates = true

    init(
        at location: Location = Location(fileSystem: .local, path: .root), selection: Selection = Selection(),
        icons: LocalIcons = LocalIcons { _ in nil }, mode: ViewMode = .list
    ) {
        tab = TabModel(location: location, listing: ListingModel(clock: clock))
        tab.selection = selection
        let other = TabModel(location: location)
        model = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: other))
        tab.viewMode = mode
        columnView = mode == .columns ? ColumnViewController(tab: tab, window: model) : nil
        list =
            mode == .columns ? nil : ListViewController(tab: tab, window: model, table: listTable, icons: icons)
        window = OffscreenWindow(showing: columnView ?? list!)
        followController()
    }

    func close() {
        window.close()
    }

    func releaseController() {
        list = nil
    }

    /// A navigation in column view has another controller.
    private func followController() {
        controller.didApply = { [weak self] in self?.didApply($0) }
    }

    private func didApply(_ update: ListingUpdate) {
        applied.append(update)
        guard checksUpdates else { return }
        let rows = controller.dataSource.rows
        #expect(rows.entries == update.rows.entries)
        #expect(rows.order == update.rows.order)
        #expect(rows.indexByName == update.rows.indexByName)
        expectShown(update.rows, "after \(update.change)")
    }

    /// Reads the cells and the row views of the table.
    func expectShown(_ rows: ListingRows, _ comment: Comment? = nil, at location: SourceLocation = #_sourceLocation) {
        window.update()
        #expect(table.numberOfRows == rows.order.count, comment, sourceLocation: location)
        #expect(shown(.name) == rows.displays, comment, sourceLocation: location)
        let text = ListText()
        if columnView != nil { return }
        #expect(
            shown(.size) == rows.order.map { text.text(for: .size, of: rows.entries[Int($0)]) }, comment,
            sourceLocation: location)
        table.enumerateAvailableRowViews { view, row in
            #expect(
                view.accessibilityIdentifier() == "pane.list.row." + rows.displays[row], comment,
                sourceLocation: location)
        }
    }

    /// The texts of one column: the visible cells as they are, and the others as the table gets them.
    func shown(_ field: ColumnSpec.Field) -> [String?] {
        (0..<table.numberOfRows).map { cell(field, $0)?.content?.text }
    }

    /// nil also without such a row: AppKit would end the whole test run.
    func cell(_ field: ColumnSpec.Field, _ row: Int) -> ListCellView? {
        guard row < table.numberOfRows else { return nil }
        return table.view(atColumn: table.column(withIdentifier: field.identifier), row: row, makeIfNecessary: true)
            as? ListCellView
    }

    // MARK: Listing

    /// Moves the clock too, so that every pending batch is applied. On a busy Mac the time can pass in a few turns.
    func wait(
        until condition: @MainActor () -> Bool, at location: SourceLocation = #_sourceLocation
    ) async {
        let deadline = ContinuousClock.now + .seconds(20)
        var turns = 0
        while !condition() {
            turns += 1
            guard turns < 50 || ContinuousClock.now < deadline else {
                Issue.record("The condition was not met in time", sourceLocation: location)
                return
            }
            clock.advance(by: .milliseconds(50))
            try? await Task.sleep(for: .milliseconds(1))
        }
        window.update()
    }

    /// Time for everything that has been started to finish.
    func settle() async {
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        window.update()
    }

    /// Returns after the next update that `action` causes and that has this kind of change.
    @discardableResult
    func apply(
        _ action: () -> Void, until isLast: (ListingUpdate) -> Bool = { $0.change != .stateChanged },
        at location: SourceLocation = #_sourceLocation
    ) async -> ListingUpdate? {
        followController()
        let count = applied.count
        action()
        await wait(until: { applied.dropFirst(count).contains(where: isLast) }, at: location)
        return applied.dropFirst(count).last(where: isLast)
    }

    /// Lists these batches, one update for each, and leaves the listing `partial`.
    func list(_ batches: [[Entry]]) async -> ListingFileSystem {
        let files = ListingFileSystem(InMemoryFileSystem(), batches: batches)
        tab.listing.list(tab.location.path, on: files)
        for _ in batches {
            await apply { files.release() }
        }
        return files
    }

    func finish(_ files: ListingFileSystem, list: Int = 1) async {
        await apply({ files.release(ofList: list) }, until: { $0.state == .loaded })
    }

    func load(_ entries: [Entry]) async {
        await finish(list([entries]))
    }

    /// Lists the folder of `fileSystem`, or reads it again, to the end.
    func read(_ fileSystem: InMemoryFileSystem, isRefresh: Bool) async {
        await apply(
            { isRefresh ? tab.listing.refresh() : tab.listing.list(tab.location.path, on: fileSystem) },
            until: { $0.state == .loaded && !$0.isRefreshing })
    }

    // MARK: Table

    private var clip: NSClipView { controller.scrollView.contentView }
    private var top: CGFloat { clip.bounds.minY + clip.contentInsets.top }
    var isAtTop: Bool { abs(top) < 0.5 }

    /// The first visible row below the header, and how far it is above that edge.
    var topRow: (name: String, offset: CGFloat)? {
        // A rectangle, because the list has a margin above its first row.
        let rows = table.rows(in: NSRect(x: 0, y: top, width: 1, height: 40))
        let row = rows.location
        guard rows.length > 0, let name = cell(.name, row)?.content?.text else { return nil }
        return (name, table.rect(ofRow: row).minY - top)
    }

    /// As a user would: the offset is hidden above the edge.
    func scroll(to row: Int, offset: CGFloat = 0) {
        clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset - clip.contentInsets.top))
        controller.scrollView.reflectScrolledClipView(clip)
        window.update()
    }

    func scrollToBottom() {
        clip.scroll(to: NSPoint(x: 0, y: table.frame.maxY - clip.bounds.height))
        controller.scrollView.reflectScrolledClipView(clip)
        window.update()
    }

    func select(_ displays: [String]) {
        let rows = displays.compactMap { controller.dataSource.row(of: name($0)) }
        table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
    }

    var selected: [String] {
        table.selectedRowIndexes.compactMap { cell(.name, $0)?.content?.text }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ListDataSource {
    // MARK: Rows

    @Test("Batches are inserted, never reloaded")
    func batches() async {
        let pane = TestPane()
        defer { pane.close() }
        let reloads = pane.reloads
        let files = await pane.list([batch("m", 0..<40), batch("a", 0..<5) + batch("z", 0..<5), batch("n", 0..<3)])
        await pane.finish(files)
        #expect(pane.reloads == reloads)
        #expect(pane.applied.filter { if case .inserted = $0.change { true } else { false } }.count == 3)
        #expect(pane.shown(.name) == pane.tab.listing.rows.displays)
    }

    @Test("After any sequence of changes the table shows the model's order", arguments: 0..<4)
    func randomSequence(seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        let memory = InMemoryFileSystem(listBatchSize: 7)
        for number in 0..<60 {
            try await memory.writeFile(
                .root.appending("f\(number)"), Data(count: Int.random(in: 0..<5, using: &random)))
        }
        let pane = TestPane()
        defer { pane.close() }
        await pane.read(memory, isRefresh: false)
        pane.scroll(to: 20)
        for step in 0..<25 {
            pane.select((0..<4).map { _ in "f\(Int.random(in: 0..<60, using: &random))" })
            let expected = pane.tab.selection.names
            switch Int.random(in: 0..<6, using: &random) {
            case 0:
                await pane.read(memory, isRefresh: false)
            case 1:
                let key = [SortKey.name, .size, .kind].filter { $0 != pane.tab.sort.key }.randomElement(using: &random)!
                await pane.apply { pane.tab.sort = Sort(key: key, ascending: Bool.random(using: &random)) }
            default:
                for _ in 0..<Int.random(in: 1..<8, using: &random) {
                    let path = try VFSPath.root.appending("f\(Int.random(in: 0..<80, using: &random))")
                    if Bool.random(using: &random) {
                        try? await memory.remove(path)
                    } else {
                        let data = Data(count: Int.random(in: 0..<9_000, using: &random))
                        try await memory.writeFile(path, data, options: WriteOptions(mode: .truncate))
                    }
                }
                await pane.read(memory, isRefresh: true)
            }
            pane.expectShown(pane.tab.listing.rows, "seed \(seed), step \(step)")
            let listed = expected.filter { pane.controller.dataSource.row(of: $0) != nil }
            #expect(pane.tab.selection.names == listed)
            #expect(Set(pane.selected.map(name)) == listed)
        }
        let kinds = Set(pane.applied.map { String("\($0.change)".prefix(5)) })
        #expect(kinds.isSuperset(of: ["inser", "refre", "reset"]))
    }

    @Test("A refresh inserts, removes and moves rows and rewrites changed cells in place")
    func refresh() async throws {
        let memory = InMemoryFileSystem()
        for name in ["a", "b", "c", "d", "e"] {
            try await memory.writeFile(.root.appending(name), Data(count: 1))
        }
        let pane = TestPane()
        defer { pane.close() }
        await pane.read(memory, isRefresh: false)
        let cell = try #require(pane.cell(.size, 2))
        let reloads = pane.reloads
        try await memory.remove(.root.appending("a"))
        try await memory.writeFile(.root.appending("bb"), Data())
        try await memory.writeFile(
            .root.appending("c"), Data(count: 7_000), options: WriteOptions(mode: .truncate))
        await pane.read(memory, isRefresh: true)
        #expect(
            pane.applied.contains {
                if case .refreshed(removed: [0], inserted: [1], updated: let updated) = $0.change {
                    updated.contains(2)
                } else {
                    false
                }
            })
        #expect(pane.reloads == reloads)
        #expect(pane.shown(.name) == ["b", "bb", "c", "d", "e"])
        #expect(pane.cell(.size, 2) === cell)
    }

    @Test("Updates that queue before the first is applied are applied to their own rows")
    func queuedUpdates() async {
        let pane = TestPane()
        defer { pane.close() }
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [batch("m", 0..<30), batch("a", 0..<10)])
        pane.tab.listing.list(.root, on: files)
        await pane.apply { files.release() }
        var queued = 0
        // The task is made before the commit, so it runs before the list, which the commit wakes.
        pane.tab.listing.beforeCommit = {
            pane.tab.listing.beforeCommit = nil
            Task {
                let isCommitted = pane.tab.listing.entries.count == 40
                pane.tab.listing.list(.root, on: files)
                pane.tab.listing.refresh()
                queued = isCommitted && pane.applied.last?.rows.order.count == 30 ? 1 : 0
            }
        }
        let count = pane.applied.count
        await pane.apply({ files.release() }, until: { $0.change == .reset })
        #expect(queued == 1, "Nothing was queued")
        #expect(pane.applied.dropFirst(count).map(\.rows.order.count).starts(with: [40, 0]))
        await pane.apply { files.release(ofList: 2) }
        await pane.apply { files.release(ofList: 2) }
        #expect(pane.table.numberOfRows == 40)
    }

    @Test("The rows of a listing, a re-sort and a refresh are built off the main actor and used as they are")
    func rowsAreTakenUnchanged() async throws {
        let memory = InMemoryFileSystem(listBatchSize: 50)
        for number in 0..<200 {
            try await memory.writeFile(.root.appending("f\(number)"), Data(count: number % 13))
        }
        let files = ListingFileSystem(memory)
        let pane = TestPane()
        defer { pane.close() }
        pane.tab.listing.list(.root, on: files)
        for _ in 0..<4 {
            await pane.apply { files.release() }
        }
        await pane.finish(files)
        await pane.apply { pane.tab.sort = Sort(key: .size, ascending: false) }
        for number in 0..<20 {
            try await memory.writeFile(
                .root.appending("f\(number * 11)"), Data(count: 40), options: WriteOptions(mode: .truncate))
        }
        let refreshed = await pane.apply {
            pane.tab.listing.refresh()
            files.release(6, ofList: 2)
        }
        // TestPane compares the rows after every update; ListingContents stops the process on the main queue.
        guard case .refreshed = refreshed?.change else {
            Issue.record("\(String(describing: refreshed?.change))")
            return
        }
        #expect(pane.applied.count >= 7)
    }

    // MARK: Selection and scroll position

    @Test("A selection survives inserts above it, a re-sort and a refresh")
    func selection() async throws {
        let memory = InMemoryFileSystem(listBatchSize: 20)
        for number in 10..<50 {
            try await memory.writeFile(.root.appending("f\(number)"), Data(count: 60 - number))
        }
        let files = ListingFileSystem(memory)
        let pane = TestPane()
        defer { pane.close() }
        pane.tab.sort = Sort(key: .name, ascending: false)
        pane.tab.listing.list(.root, on: files)
        await pane.apply { files.release() }
        pane.select(["f12", "f20"])
        #expect(pane.tab.selection.names == names(["f12", "f20"]))
        await pane.apply { files.release() }
        #expect(pane.selected == ["f20", "f12"])
        await pane.finish(files)
        await pane.apply { pane.tab.sort = Sort(key: .size) }
        #expect(pane.selected == ["f20", "f12"])
        await pane.apply { pane.tab.sort = Sort() }
        #expect(pane.selected == ["f12", "f20"])
        try await memory.remove(.root.appending("f10"))
        try await memory.writeFile(.root.appending("f00"), Data())
        try await memory.remove(.root.appending("f20"))
        await pane.apply {
            pane.tab.listing.refresh()
            files.release(4, ofList: 2)
        }
        #expect(pane.selected == ["f12"])
        #expect(pane.tab.selection.names == names(["f12"]))
    }

    @Test("The top visible row keeps its offset when rows are inserted above it")
    func scrollPosition() async throws {
        let pane = TestPane()
        defer { pane.close() }
        let files = ListingFileSystem(
            InMemoryFileSystem(), batches: [batch("m", 0..<200), batch("a", 0..<50) + batch("z", 0..<50)])
        pane.tab.listing.list(.root, on: files)
        await pane.apply { files.release() }
        pane.scroll(to: 100, offset: 7)
        #expect(try #require(pane.topRow) == ("m00100", -7))
        #expect(pane.tab.scrollAnchor == name("m00100"))
        await pane.apply { files.release() }
        #expect(try #require(pane.topRow) == ("m00100", -7))
        #expect(pane.tab.scrollAnchor == name("m00100"))
        #expect(pane.controller.dataSource.row(of: name("m00100")) == 150)
    }

    @Test("At the bottom too, the top visible row keeps its offset when rows are inserted above it")
    func scrollPositionAtBottom() async throws {
        let pane = TestPane()
        defer { pane.close() }
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [batch("m", 0..<200), batch("a", 0..<50)])
        pane.tab.listing.list(.root, on: files)
        await pane.apply { files.release() }
        pane.scrollToBottom()
        #expect(pane.table.rows(in: pane.table.visibleRect).contains(199))
        let before = try #require(pane.topRow)
        await pane.apply { files.release() }
        #expect(pane.table.numberOfRows == 250)
        #expect(try #require(pane.topRow) == before)
    }

    @Test("When the top row is removed, the next one that is left keeps its offset")
    func scrollPositionAfterRemoval() async throws {
        let memory = InMemoryFileSystem()
        for number in 100..<200 {
            try await memory.writeFile(.root.appending("f\(number)"), Data())
        }
        let pane = TestPane()
        defer { pane.close() }
        await pane.read(memory, isRefresh: false)
        pane.scroll(to: 50, offset: 5)
        let height = pane.table.rect(ofRow: 1).minY - pane.table.rect(ofRow: 0).minY
        for name in ["f110", "f150", "f151"] {
            try await memory.remove(.root.appending(name))
        }
        await pane.read(memory, isRefresh: true)
        // f152 stays where it was, two rows below the edge, so rows from above fill the space.
        #expect(try #require(pane.topRow) == ("f148", -5))
        let row = try #require(pane.controller.dataSource.row(of: name("f152")))
        let top = try #require(pane.controller.dataSource.row(of: name("f148")))
        #expect(pane.table.rect(ofRow: row).minY - pane.table.rect(ofRow: top).minY == 2 * height)
        #expect(pane.tab.scrollAnchor == name("f148"))
    }

    @Test("At the top the list stays at the top, and has no scroll anchor")
    func staysAtTop() async {
        let pane = TestPane()
        defer { pane.close() }
        let files = await pane.list([batch("m", 0..<100), batch("a", 0..<50)])
        #expect(pane.isAtTop)
        #expect(pane.topRow?.name == "a00000")
        #expect(pane.tab.scrollAnchor == nil)
        await pane.finish(files)
    }

    @Test("A re-sort scrolls the first selected row into view, or else the previous top row")
    func resortScrolls() async {
        let pane = TestPane()
        defer { pane.close() }
        await pane.load(batch("m", 0..<300))
        pane.scroll(to: 40)
        await pane.apply { pane.tab.sort = Sort(ascending: false) }
        #expect(pane.topRow?.name == "m00040")
        pane.select(["m00250"])
        await pane.apply { pane.tab.sort = Sort() }
        #expect(pane.table.rows(in: pane.table.visibleRect).contains(250))
        await pane.apply { pane.tab.filter = "m0001" }
        #expect(pane.table.numberOfRows == 10)
        await pane.apply({ pane.tab.filter = "nothing" }, until: { $0.rows.order.isEmpty })
        #expect(pane.isAtTop)
    }

    @Test("A step in the table moves the anchor by the rules of Selection")
    func anchor() async {
        let pane = TestPane()
        defer { pane.close() }
        var modifiers: NSEvent.ModifierFlags = []
        pane.controller.modifierFlags = { modifiers }
        await pane.load(batch("m", 0..<10))
        pane.select(["m00002"])
        #expect(pane.tab.selection.anchor == name("m00002"))
        pane.select(["m00002", "m00005"])
        #expect(pane.tab.selection.anchor == name("m00005"))
        pane.select(["m00002", "m00005", "m00007"])
        pane.select(["m00002", "m00007"])
        #expect(pane.tab.selection.anchor == name("m00007"))
        modifiers = .shift
        pane.select(["m00002", "m00007", "m00008"])
        #expect(pane.tab.selection.anchor == name("m00007"))
        #expect(pane.tab.selection.names == names(["m00002", "m00007", "m00008"]))
    }

    @Test("Selecting and extending in the table clear the focus row, and switching one row on or off leaves it")
    func focusRow() async {
        let pane = TestPane()
        defer { pane.close() }
        var modifiers: NSEvent.ModifierFlags = []
        pane.controller.modifierFlags = { modifiers }
        await pane.load(batch("m", 0..<10))
        func focusRow(selecting rows: [String], with flags: NSEvent.ModifierFlags) -> FileName? {
            pane.tab.selection.focusRow = name("m00009")
            modifiers = flags
            pane.select(rows)
            return pane.tab.selection.focusRow
        }
        #expect(focusRow(selecting: ["m00002"], with: []) == nil)
        #expect(focusRow(selecting: ["m00002", "m00005"], with: .command) == name("m00009"))
        #expect(focusRow(selecting: ["m00002"], with: .command) == name("m00009"))
        #expect(focusRow(selecting: ["m00002", "m00003"], with: .shift) == nil)
    }

    @Test("A selection made elsewhere shows in the table and is not changed by it")
    func selectionFromModel() async {
        let pane = TestPane()
        defer { pane.close() }
        await pane.load(batch("m", 0..<10))
        let selection = Selection(
            names: names(["m00001", "m00004"]), anchor: name("m00009"), focusRow: name("m00003"))
        pane.tab.selection = selection
        await pane.wait { pane.table.selectedRowIndexes == [1, 4] }
        await pane.settle()
        #expect(pane.tab.selection == selection)
        pane.tab.selection.names = []
        await pane.wait { pane.table.selectedRowIndexes.isEmpty }
    }

    // MARK: Navigation

    @Test("The folder just left is selected when its row arrives in a later batch")
    func enclosingFolder() async throws {
        let pane = TestPane(at: try location("left"))
        defer { pane.close() }
        await pane.load(batch("x", 0..<10))
        pane.tab.goToEnclosingFolder()
        let batches = [[folder("a")], [folder("b")], [folder("left")], [folder("c")]]
        let files = ListingFileSystem(InMemoryFileSystem(), batches: batches)
        pane.tab.listing.list(.root, on: files)
        await pane.apply { files.release() }
        await pane.apply { files.release() }
        #expect(pane.tab.selection.names == names(["left"]))
        #expect(pane.selected.isEmpty)
        await pane.apply { files.release() }
        #expect(pane.selected == ["left"])
        await pane.apply { files.release() }
        await pane.finish(files)
        #expect(pane.selected == ["left"])
        #expect(pane.tab.selection == Selection(names: names(["left"]), anchor: name("left")))
    }

    @Test("A selected name that never arrives is dropped when the listing is loaded, not before")
    func unlistedSelection() async {
        let pane = TestPane(selection: Selection(names: names(["m00001", "gone"])))
        defer { pane.close() }
        let files = await pane.list([batch("m", 0..<5), batch("n", 0..<5)])
        #expect(pane.tab.selection.names == names(["m00001", "gone"]))
        await pane.finish(files)
        #expect(pane.tab.selection.names == names(["m00001"]))
        #expect(pane.selected == ["m00001"])
    }

    @Test("Updates of the old folder that are queued when Back is called are dropped")
    func queuedUpdatesOfOldFolder() async throws {
        let first = batch("m", 0..<200)
        let pane = TestPane(at: try location("first"))
        defer { pane.close() }
        await pane.load(first)
        pane.scroll(to: 90)
        pane.select(["m00095"])
        let selection = pane.tab.selection
        pane.tab.navigate(to: try location("second"))

        let memory = InMemoryFileSystem()
        try await memory.createDirectory(.root.appending("second"))
        let second = try VFSPath.root.appending("second")
        for number in 0..<50 {
            try await memory.writeFile(second.appending("n\(number)"), Data())
        }
        await pane.read(memory, isRefresh: false)
        #expect(pane.table.numberOfRows == 50)
        try await memory.remove(second.appending("n3"))
        let count = pane.applied.count
        var queued: ListingState?
        // The task is made before the commit, so it runs before the list, which the commit wakes.
        pane.tab.listing.beforeCommit = {
            pane.tab.listing.beforeCommit = nil
            Task {
                queued = pane.tab.listing.entries.count == 49 ? pane.tab.listing.state : nil
                pane.tab.goBack()
            }
        }
        pane.tab.listing.refresh()
        await pane.wait { queued != nil }
        #expect(queued == .loaded)
        await pane.settle()
        #expect(!pane.applied.dropFirst(count).contains { $0.rows.entries.count == 49 })
        #expect(pane.tab.selection == selection)
        #expect(pane.tab.scrollAnchor == name("m00090"))
        #expect(pane.table.numberOfRows == 0)

        await pane.load(first)
        #expect(pane.selected == ["m00095"])
        #expect(pane.topRow?.name == "m00090")
        #expect(pane.tab.selection == selection)
        #expect(pane.tab.scrollAnchor == name("m00090"))
    }

    @Test("The scroll anchor waits for its row, unless the user scrolls first", arguments: [false, true])
    func pendingAnchor(userScrolls: Bool) async throws {
        let pane = TestPane(at: try location("first"))
        defer { pane.close() }
        await pane.load(batch("m", 0..<200))
        pane.scroll(to: 150)
        pane.tab.navigate(to: try location("second"))
        await pane.wait { pane.table.numberOfRows == 0 }
        #expect(pane.tab.scrollAnchor == nil)
        pane.tab.goBack()
        let batches = [batch("m", 0..<100), batch("m", 100..<200), batch("a", 0..<20)]
        let files = ListingFileSystem(InMemoryFileSystem(), batches: batches)
        pane.tab.listing.list(pane.tab.location.path, on: files)
        await pane.apply { files.release() }
        #expect(pane.tab.scrollAnchor == name("m00150"))
        #expect(pane.isAtTop)
        if userScrolls {
            pane.scroll(to: 30)
            #expect(pane.tab.scrollAnchor == name("m00030"))
        }
        await pane.apply { files.release() }
        await pane.apply { files.release() }
        await pane.finish(files)
        #expect(pane.topRow?.name == (userScrolls ? "m00030" : "m00150"))
        #expect(pane.tab.scrollAnchor == name(userScrolls ? "m00030" : "m00150"))
    }

    @Test("Going to the same location takes a new baseline")
    func sameLocation() async throws {
        let pane = TestPane(at: try location("first"))
        defer { pane.close() }
        await pane.load(batch("m", 0..<100))
        pane.scroll(to: 50)
        let baselines = pane.controller.generation
        pane.tab.navigate(to: pane.tab.location)
        await pane.wait { pane.controller.generation > baselines }
        #expect(pane.controller.generation == baselines + 1)
        #expect(pane.table.numberOfRows == 0)
        #expect(pane.isAtTop)
        await pane.load(batch("k", 0..<7))
        #expect(pane.table.numberOfRows == 7)
    }

    // MARK: Cells

    @Test("Scrolling through every row reads nothing, and icons are never read on the main thread")
    func noInputOutput() async throws {
        let onMain = Mutex(false)
        let requests = Mutex(0)
        let icons = LocalIcons { _ in
            let isMain = pthread_main_np() != 0
            onMain.withLock { $0 = $0 || isMain }
            requests.withLock { $0 += 1 }
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        let pane = TestPane(icons: icons)
        defer { pane.close() }
        pane.checksUpdates = false
        let files = await pane.list([batch("m", 0..<2_000), batch("a", 0..<1_000)])
        await pane.finish(files)
        files.trapFromNowOn()
        let page = pane.table.rows(in: pane.table.visibleRect).length - 2
        try #require(page > 5)
        var seen = Set<String>()
        for row in stride(from: 0, to: 3_000, by: page) {
            pane.scroll(to: row)
            pane.table.enumerateAvailableRowViews { view, _ in
                if let text = (view.view(atColumn: 0) as? ListCellView)?.content?.text { seen.insert(text) }
            }
        }
        #expect(seen.count == 3_000)
        let before = requests.withLock { $0 }
        await pane.wait { requests.withLock { $0 } > before }
        #expect(!onMain.withLock { $0 })
    }

    @Test("The icon of a local file is written into the row that shows its name when it arrives")
    func localIcons() async {
        let icon = NSImage(size: NSSize(width: 16, height: 16))
        let (stream, gate) = AsyncStream.makeStream(of: Void.self)
        let icons = LocalIcons { url in
            for await _ in stream { break }
            return url.lastPathComponent == "m00001" ? icon : nil
        }
        let pane = TestPane(icons: icons)
        defer { pane.close() }
        let files = await pane.list([[file("m00001"), file("m00002")]])
        #expect(pane.cell(.name, 0)?.content?.icon !== icon)
        await pane.finish(files)
        await pane.apply { pane.tab.sort = Sort(ascending: false) }
        gate.finish()
        await pane.wait { pane.cell(.name, 1)?.content?.icon === icon }
        #expect(pane.cell(.name, 0)?.content?.icon !== icon)
        #expect(pane.cell(.name, 0)?.content?.icon != nil)
        #expect(pane.cell(.size, 1)?.content?.icon == nil)
    }

    @Test("No file is read for the icons of a server's rows")
    func remoteIcons() async {
        let requests = Mutex(0)
        let icons = LocalIcons { _ in
            requests.withLock { $0 += 1 }
            return nil
        }
        let pane = TestPane(at: Location(fileSystem: .connection(UUID()), path: .root), icons: icons)
        defer { pane.close() }
        await pane.load([file("a"), file("b")])
        await pane.settle()
        #expect(requests.withLock { $0 } == 0)
        #expect(pane.cell(.name, 0)?.content?.icon != nil)
    }

    @Test("Kind shows the text that sorting uses, and hidden files are dimmed")
    func cells() async throws {
        let pane = TestPane()
        defer { pane.close() }
        pane.tab.listing.arrangement.showsHiddenFiles = true
        let entries = [folder("d"), file("a.pdf"), file("b.nosuchtype"), file(".c", isHidden: true)]
        await pane.load(entries)
        var kinds = KindText()
        let rows = pane.controller.dataSource.rows
        #expect(pane.shown(.kind) == rows.order.map { kinds.text(for: rows.entries[Int($0)]) })
        for row in entries.indices {
            let isHidden = pane.controller.dataSource.entry(at: row).isHidden
            #expect(pane.cell(.name, row)?.content?.isDimmed == isHidden)
            #expect(pane.cell(.kind, row)?.content?.isDimmed == false)
        }
    }

    // MARK: Table settings

    @Test("A click on a header sorts by its column, and a second one turns the order round")
    func headerClick() async throws {
        let pane = TestPane()
        defer { pane.close() }
        await pane.load([file("a", size: 3), file("b", size: 1), file("c", size: 2)])
        await pane.apply { pane.clickHeader(.size) }
        #expect(pane.tab.sort == Sort(key: .size))
        #expect(pane.shown(.name) == ["b", "c", "a"])
        await pane.apply { pane.clickHeader(.size) }
        #expect(pane.tab.sort == Sort(key: .size, ascending: false))
        #expect(pane.shown(.name) == ["a", "c", "b"])

        await pane.apply { pane.tab.sort = Sort(key: .name, ascending: false) }
        await pane.settle()
        let descriptor = try #require(pane.table.sortDescriptors.first)
        #expect(descriptor.key == "name" && !descriptor.ascending)
        #expect(pane.tab.sort == Sort(key: .name, ascending: false))
    }

    @Test("Moving, resizing and the header's menu change the columns of the tab, and the other way round")
    func columns() async throws {
        let pane = TestPane()
        defer { pane.close() }
        await pane.load([file("a")])
        func columns() -> [String] { pane.table.tableColumns.map(\.identifier.rawValue) }
        #expect(columns() == ["name", "modified", "size", "kind"])
        #expect(pane.tab.columns == ColumnSpec.defaults)

        pane.table.moveColumn(3, toColumn: 1)
        #expect(pane.tab.columns.map(\.field) == [.name, .kind, .modified, .size])
        pane.table.tableColumns[1].width = 200
        #expect(pane.tab.columns[1] == ColumnSpec(.kind, width: 200))
        #expect(pane.tab.columns[0].width == nil)

        let menu = try #require(pane.table.headerView?.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(
            menu.items.map(\.title) == ["Date Modified", "Size", "Kind", "Date Created", "Permissions", "Owner"])
        #expect(menu.items.map(\.state) == [.on, .on, .on, .off, .off, .off])
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 4)
        #expect(pane.tab.columns.map(\.field) == [.name, .kind, .modified, .permissions])
        await pane.wait { columns() == ["name", "kind", "modified", "permissions"] }
        #expect(pane.shown(.permissions) == ["—"])

        pane.tab.columns = [ColumnSpec(.owner, width: 77), ColumnSpec(.name)]
        await pane.wait { columns() == ["owner", "name"] }
        await pane.settle()
        #expect(pane.table.tableColumns[0].width == 77)
        #expect(pane.tab.columns == [ColumnSpec(.owner, width: 77), ColumnSpec(.name)])
    }

    @Test("Density and text size set the row height and keep the top row")
    func density() async {
        let pane = TestPane()
        defer { pane.close() }
        await pane.load(batch("m", 0..<200))
        #expect(pane.table.rowHeight == 24)
        pane.scroll(to: 100)
        for (density, height) in [(Density.compact, 20.0), (.comfortable, 28), (.regular, 24)] {
            pane.model.density = density
            await pane.wait { pane.table.rowHeight == height }
            #expect(pane.topRow?.name == "m00100")
            #expect(pane.tab.scrollAnchor == name("m00100"))
        }
        pane.model.listTextSize = 18
        await pane.wait { pane.table.rowHeight > 24 }
        #expect(pane.topRow?.name == "m00100")

        #expect(ListMetrics(density: .compact, textSize: 13).nameFont.pointSize == 12)
        #expect(ListMetrics(density: .comfortable, textSize: 13).iconSize == 18)
        #expect(ListMetrics(density: .regular, textSize: 18).iconSize == 22)
        #expect(ListMetrics(density: .regular, textSize: 10).rowHeight == 24)
    }

    @Test("The table, every row and every header have an accessibility identifier")
    func accessibilityIdentifiers() async {
        let pane = TestPane()
        defer { pane.close() }
        func rows() -> [String] {
            var rows: [Int: String] = [:]
            pane.table.enumerateAvailableRowViews { view, row in rows[row] = view.accessibilityIdentifier() }
            return rows.sorted { $0.key < $1.key }.map(\.value)
        }
        #expect(pane.table.accessibilityIdentifier() == "pane.list")
        let files = await pane.list([[file("m"), file("n")], [file("a")]])
        await pane.finish(files)
        #expect(rows() == ["pane.list.row.a", "pane.list.row.m", "pane.list.row.n"])
        await pane.apply { pane.tab.sort = Sort(ascending: false) }
        #expect(rows() == ["pane.list.row.n", "pane.list.row.m", "pane.list.row.a"])
        #expect(
            pane.headerIdentifiers == [
                "pane.list.header.name", "pane.list.header.modified", "pane.list.header.size", "pane.list.header.kind",
            ])
    }

    @Test("A filled list can leave its window, as when its tab is replaced")
    func leavesWindow() async {
        let pane = TestPane()
        defer { pane.close() }
        pane.checksUpdates = false
        await pane.load(batch("m", 0..<20_000))
        weak let controller = pane.controller
        let empty = NSViewController()
        empty.view = NSView()
        pane.window.contentViewController = empty
        pane.releaseController()
        await pane.wait { controller == nil }
        pane.window.update()
        #expect(pane.table.window == nil)
    }

    @Test("The controller is freed when it is released, also while it waits for a change")
    func release() async {
        let pane = TestPane()
        await pane.load(batch("m", 0..<50))
        weak let controller = pane.controller
        #expect(controller != nil)
        pane.close()
        pane.releaseController()
        await pane.wait { controller == nil }
    }
}

extension TestPane {
    /// The elements that an assistive app and a UI test get for the headers, which are not the header cells themselves.
    private var headers: [NSObject] {
        (table.headerView?.accessibilityChildren() ?? []).compactMap { $0 as? NSObject }
    }

    fileprivate var headerIdentifiers: [String?] {
        let read = NSSelectorFromString("accessibilityAttributeValue:")
        return headers.map { $0.perform(read, with: "AXIdentifier")?.takeUnretainedValue() as? String }
    }

    /// The table treats a press as a click. A mouse event is no choice here: the header tracks the mouse in a run loop of
    /// its own, and when that ends the test process ends too, with exit code 0.
    fileprivate func clickHeader(_ field: ColumnSpec.Field) {
        let header = headers[table.column(withIdentifier: field.identifier)]
        header.perform(NSSelectorFromString("accessibilityPerformAction:"), with: "AXPress")
    }
}
