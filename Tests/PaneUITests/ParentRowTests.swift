import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private typealias Sort = AppCore.SortDescriptor  // Foundation has one too

/// The view modes with a parent row.
private let modes: [ViewMode] = [.list, .icons]

private func file(_ display: String, size: UInt64 = 1, isHidden: Bool = false) -> Entry {
    Entry(name: name(display), kind: .file, size: size, isHidden: isHidden, backendSpecific: [:])
}

private func files(_ letters: String) -> [Entry] { letters.map { file(String($0)) } }

private func files(_ numbers: some Sequence<Int>) -> [Entry] {
    numbers.map { file(String(format: "%05d", $0)) }
}

/// The list or the icon view of a tab at /a/b, in an off-screen window. Checks after every update that the view shows the
/// parent row, if it has one, and then the rows of that update.
@MainActor private final class Pane {
    let clock = ManualClock()
    let tab: TabModel
    let model: WindowModel
    let controller: FileViewController
    let window: OffscreenWindow
    private(set) var applied: [ListingUpdate] = []

    var other: TabModel { model.pane(.second).currentTab }
    var content: any FileContentView { controller.content }
    var table: FileTable { content as! FileTable }
    var grid: IconGrid { content as! IconGrid }
    private var isList: Bool { content is FileTable }

    init(_ mode: ViewMode, at folder: VFSPath = path("a", "b"), hasRow: Bool = true) {
        let location = Location(fileSystem: .local, path: folder)
        tab = TabModel(location: location, listing: ListingModel(clock: clock))
        tab.viewMode = mode
        let settings = SettingsModel()
        settings.showsParentFolderRow = hasRow
        model = WindowModel(
            first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: location)), settings: settings)
        let icons = LocalIcons { _ in nil }
        controller =
            mode == .icons
            ? IconViewController(tab: tab, window: model, icons: icons, thumbnails: icons)
            : ListViewController(tab: tab, window: model, table: FileTable(), icons: icons)
        window = OffscreenWindow(showing: controller)
        window.makeFirstResponder(content)
        controller.modifierFlags = { [] }
        controller.didApply = { [weak self] update in
            self?.applied.append(update)
            self?.expectShown(update.rows, "after \(update.change)")
        }
    }

    func close() { window.close() }

    // MARK: Listing

    /// Moves the clock too, so that every pending batch is applied.
    func wait(until condition: @MainActor () -> Bool, at place: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition was not met in time", sourceLocation: place)
                return
            }
            clock.advance(by: .milliseconds(50))
            try? await Task.sleep(for: .milliseconds(1))
        }
        window.update()
    }

    func apply(
        _ action: () -> Void, until isLast: (ListingUpdate) -> Bool = { $0.change != .stateChanged },
        at place: SourceLocation = #_sourceLocation
    ) async {
        let count = applied.count
        action()
        await wait(until: { applied.dropFirst(count).contains(where: isLast) }, at: place)
    }

    func load(_ entries: [Entry]) async {
        let source = ListingFileSystem(InMemoryFileSystem(), batches: [entries])
        tab.listing.list(tab.location.path, on: source)
        if !entries.isEmpty { await apply { source.release() } }
        await apply({ source.release(entries.isEmpty ? 2 : 1) }, until: { $0.state == .loaded })
    }

    /// Lists the folder of `source`, or reads it again, to the end.
    func read(_ source: InMemoryFileSystem, isRefresh: Bool) async {
        await apply(
            { isRefresh ? tab.listing.refresh() : tab.listing.list(tab.location.path, on: source) },
            until: { $0.state == .loaded && !$0.isRefreshing })
    }

    func setRow(_ isShown: Bool) async {
        model.settings.showsParentFolderRow = isShown
        await updated()
        window.update()
    }

    // MARK: Rows

    var rowCount: Int { isList ? table.numberOfRows : grid.numberOfItems(inSection: 0) }
    /// 1 with the parent row.
    var offset: Int { controller.dataSource.hasParentRow ? 1 : 0 }

    /// The rows that have views.
    var existing: [Int] {
        guard isList else { return grid.indexPathsForVisibleItems().map(\.item).sorted() }
        var rows: [Int] = []
        table.enumerateAvailableRowViews { _, row in rows.append(row) }
        return rows.sorted()
    }

    func cell(_ field: ColumnSpec.Field, _ row: Int) -> ListCellView? {
        table.view(atColumn: table.column(withIdentifier: field.identifier), row: row, makeIfNecessary: true)
            as? ListCellView
    }

    func text(_ row: Int) -> String? {
        isList ? cell(.name, row)?.content?.text : grid.iconItem(at: row)?.icon.content?.name
    }

    func icon(_ row: Int) -> NSImage? {
        isList ? cell(.name, row)?.content?.icon : grid.iconItem(at: row)?.icon.content?.icon
    }

    func identifier(_ row: Int) -> String? {
        isList
            ? table.rowView(atRow: row, makeIfNecessary: true)?.accessibilityIdentifier()
            : grid.iconItem(at: row)?.icon.accessibilityIdentifier()
    }

    /// The rows with the ring of the keyboard.
    var rings: [Int] {
        window.update()
        return existing.filter {
            isList
                ? (table.rowView(atRow: $0, makeIfNecessary: false) as? ListRowView)?.isFocusRow == true
                : grid.iconItem(at: $0)?.icon.isFocusRow == true
        }
    }

    func expectShown(_ rows: ListingRows, _ comment: Comment? = nil, at place: SourceLocation = #_sourceLocation) {
        window.update()
        let names = rows.names
        #expect(rowCount == names.count + offset, comment, sourceLocation: place)
        for row in existing {
            let isParent = row < offset
            let expected = isParent ? ".." : names[row - offset].display
            #expect(text(row) == expected, comment, sourceLocation: place)
            let prefix = isList ? "pane.list." : "pane.icons."
            #expect(
                identifier(row) == prefix + (isParent ? "parentRow" : (isList ? "row." : "item.") + expected), comment,
                sourceLocation: place)
        }
        let selected = names.indices.filter { tab.selection.names.contains(names[$0]) }.map { $0 + offset }
        #expect(content.shownSelectedRows == IndexSet(selected), comment, sourceLocation: place)
    }

    /// The row is there, and the view shows what the listing has.
    func expectParentRow(_ comment: Comment? = nil, at place: SourceLocation = #_sourceLocation) {
        #expect(controller.dataSource.hasParentRow, comment, sourceLocation: place)
        #expect(rowCount == tab.listing.rows.order.count + 1, comment, sourceLocation: place)
        expectShown(tab.listing.rows, comment, at: place)
    }

    // MARK: Selection

    /// The names of the selected rows, which must be those of the tab.
    var selected: [String] {
        let names = content.shownSelectedRows.map { controller.dataSource.entry(at: $0).name }
        #expect(Set(names) == tab.selection.names)
        return names.map(\.display)
    }

    func select(_ names: Set<FileName>) {
        tab.selection = Selection(names: names, anchor: names.first)
        controller.followSelection()
    }

    func expectAtParentRow(_ comment: Comment? = nil, at place: SourceLocation = #_sourceLocation) {
        #expect(tab.selection == Selection(), comment, sourceLocation: place)
        #expect(content.shownSelectedRows.isEmpty, comment, sourceLocation: place)
        #expect(rings == [0], comment, sourceLocation: place)
    }

    // MARK: Scrolling

    private var clip: NSClipView { controller.scrollView.contentView }
    /// How far the top of the view is below that of the rows.
    var top: CGFloat { clip.bounds.minY + clip.contentInsets.top }

    func scroll(to row: Int, offset: CGFloat = 0) {
        clip.scroll(to: NSPoint(x: 0, y: content.frame(ofRow: row).minY + offset - clip.contentInsets.top))
        controller.scrollView.reflectScrolledClipView(clip)
        window.update()
    }

    var topRow: Int {
        content.fileRows(in: NSRect(x: 0, y: top, width: content.bounds.width, height: 40)).lowerBound
    }

    // MARK: Keys and clicks

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        controller.modifierFlags = { flags }
        window.sendEvent(key.event(flags, in: window))
        window.update()
    }

    /// Straight to the view, as after the window has found it.
    func click(_ row: Int, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) {
        controller.modifierFlags = { flags }
        content.mouseDown(with: mouse(.leftMouseDown, at: place(of: row), in: window, clicks: count, flags))
        window.update()
    }

    func place(of row: Int) -> NSPoint {
        let frame = content.frame(ofRow: row)
        return content.convert(NSPoint(x: frame.minX + 40, y: frame.midY), to: nil)
    }

    /// Only in an exit test: the view waits for the mouse up in a run loop of its own.
    func drag(from start: NSPoint, over places: [NSPoint], _ flags: NSEvent.ModifierFlags = []) {
        controller.modifierFlags = { flags }
        let following =
            places.map { mouse(.leftMouseDragged, at: $0, in: window, flags) }
            + [mouse(.leftMouseUp, at: places.last ?? start, in: window, flags)]
        PaneUITests.click(following: following) { [self] in
            content.mouseDown(with: mouse(.leftMouseDown, at: start, in: window, flags))
        }
    }

    /// As Enclosing Folder leaves it.
    func expectWentUp(_ comment: Comment? = nil, at place: SourceLocation = #_sourceLocation) {
        #expect(tab.location.path == path("a"), comment, sourceLocation: place)
        #expect(tab.selection == Selection(names: [name("b")], anchor: name("b")), comment, sourceLocation: place)
        #expect(tab.history.back.map(\.location.path) == [path("a", "b")], comment, sourceLocation: place)
    }
}

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ParentRow {
    private func pane(_ mode: ViewMode, _ letters: String = "abcdefghij") async -> Pane {
        let pane = Pane(mode)
        await pane.load(files(letters))
        return pane
    }

    // MARK: - Where the row is

    @Test("The row is the first one, whatever the sort, the filter and the hidden files", arguments: modes)
    func first(mode: ViewMode) async {
        let pane = Pane(mode)
        defer { pane.close() }
        await pane.load([file("c", size: 1), file("a", size: 3), file("b", size: 2), file(".d", isHidden: true)])
        pane.expectParentRow()
        for sort in [
            Sort(ascending: false), Sort(key: .size), Sort(key: .size, ascending: false), Sort(key: .kind),
            Sort(key: .modified, ascending: false), Sort(),
        ] {
            await pane.apply { pane.tab.sort = sort }
            pane.expectParentRow("\(sort)")
        }
        await pane.apply { pane.tab.listing.arrangement.showsHiddenFiles = true }
        #expect(pane.rowCount == 5)
        #expect(pane.text(0) == "..")
        pane.expectParentRow("hidden files")
        await pane.apply { pane.tab.filter = "b" }
        #expect(pane.rowCount == 2)
        pane.expectParentRow("filter")
        await pane.apply { pane.tab.filter = "nothing" }
        #expect(pane.rowCount == 1)
        pane.expectParentRow("filter without a match")
    }

    @Test("The row is in an empty folder, but not at the root and not in results", arguments: modes)
    func folders(mode: ViewMode) async {
        let pane = Pane(mode)
        defer { pane.close() }
        await pane.load([])
        #expect(pane.rowCount == 1)
        pane.expectParentRow("empty")

        pane.tab.navigate(to: Location(fileSystem: .local, path: .root))
        await updated()
        #expect(pane.rowCount == 0)
        await pane.load(files("abc"))
        #expect(!pane.controller.dataSource.hasParentRow)
        #expect(pane.text(0) == "a")

        pane.tab.navigate(to: Location(fileSystem: .local, path: path("a", "b")))
        await updated()
        #expect(pane.rowCount == 1)
        // The icon view gives way to the list for results.
        if mode == .list {
            pane.tab.search(for: "x")
            await updated()
            #expect(pane.rowCount == 0)
            pane.tab.endSearch()
            await updated()
            #expect(pane.rowCount == 1)
        }
    }

    @Test("No column of the column view has the row")
    func columns() async {
        let pane = TestPane(at: Location(fileSystem: .local, path: path("a", "b")), mode: .columns)
        defer { pane.close() }
        pane.model.settings.showsParentFolderRow = true
        await updated()
        await pane.load(files("abc"))
        #expect(pane.columnView?.columns.count == 3)
        for column in pane.columnView?.columns ?? [] {
            #expect(!column.list.dataSource.hasParentRow)
            #expect(column.list.table.numberOfRows == column.folder.listing.rows.order.count)
        }
        #expect(pane.selected.isEmpty)
        pane.window.makeFirstResponder(pane.table)
        pane.press(.down)
        pane.press(.up)
        #expect(pane.selected == ["a"])
    }

    @Test("It shows the icon of a folder and nothing in the other columns, and is not dimmed")
    func cells() async throws {
        let folder = Entry(name: name("d"), kind: .directory, isHidden: false, backendSpecific: [:])
        let list = Pane(.list)
        defer { list.close() }
        await list.load([folder])
        let cell = try #require(list.cell(.name, 0)?.content)
        #expect(cell.icon === list.icon(1))
        #expect(!cell.isDimmed && !cell.hasChevron)
        for field in [ColumnSpec.Field.modified, .size, .kind] {
            #expect(list.cell(field, 0)?.content?.text == "")
            #expect(list.cell(field, 1)?.content?.text != "")
        }
        let icons = Pane(.icons)
        defer { icons.close() }
        await icons.load([folder])
        let item = try #require(icons.grid.iconItem(at: 0)?.icon.content)
        #expect(item.icon === icons.icon(1))
        #expect(!item.isDimmed)
    }

    @Test("VoiceOver reads the row as the enclosing folder with its name", arguments: modes)
    func accessibility(mode: ViewMode) async throws {
        for (folder, expected) in [
            (path("a", "b", "c"), "Enclosing folder, b"), (path("a"), "Enclosing folder, /"),
        ] {
            let pane = Pane(mode, at: folder)
            defer { pane.close() }
            await pane.load(files("x"))
            if mode == .list {
                #expect(pane.cell(.name, 0)?.accessibilityValue() as? String == expected)
                #expect(pane.cell(.name, 0)?.isAccessibilityElement() == true)
                #expect(pane.cell(.size, 0)?.isAccessibilityElement() == false)
                #expect(pane.cell(.name, 1)?.accessibilityValue() as? String == "x")
                #expect(pane.cell(.size, 1)?.isAccessibilityElement() == true)
            } else {
                #expect(pane.grid.iconItem(at: 0)?.icon.accessibilityLabel() == expected)
                #expect(pane.grid.iconItem(at: 1)?.icon.accessibilityLabel() == "x")
            }
        }
    }

    // MARK: - Updates

    @Test(
        "After any sequence of changes the view shows the row and then the rows of the listing",
        arguments: modes, 0..<4)
    func randomSequence(mode: ViewMode, seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        let folder = path("a", "b")
        let memory = InMemoryFileSystem(listBatchSize: 7)
        try await memory.createDirectory(path("a"))
        try await memory.createDirectory(folder)
        for number in 0..<60 {
            try await memory.writeFile(
                folder.appending("f\(number)"), Data(count: Int.random(in: 0..<5, using: &random)))
        }
        let pane = Pane(mode)
        defer { pane.close() }
        await pane.read(memory, isRefresh: false)
        for step in 0..<25 {
            let wanted = (0..<4).map { _ in name("f\(Int.random(in: 0..<60, using: &random))") }
            pane.select(Set(wanted.filter { pane.controller.dataSource.row(of: $0) != nil }))
            let expected = pane.tab.selection.names
            switch Int.random(in: 0..<7, using: &random) {
            case 0:
                await pane.read(memory, isRefresh: false)
            case 1:
                let key = [SortKey.name, .size, .kind].filter { $0 != pane.tab.sort.key }.randomElement(using: &random)!
                await pane.apply { pane.tab.sort = Sort(key: key, ascending: Bool.random(using: &random)) }
            case 2:
                pane.scroll(to: Int.random(in: 0..<pane.rowCount, using: &random))
            default:
                for _ in 0..<Int.random(in: 1..<8, using: &random) {
                    let path = try folder.appending("f\(Int.random(in: 0..<80, using: &random))")
                    if Bool.random(using: &random) {
                        try? await memory.remove(path)
                    } else {
                        let data = Data(count: Int.random(in: 0..<9_000, using: &random))
                        try await memory.writeFile(path, data, options: WriteOptions(mode: .truncate))
                    }
                }
                await pane.read(memory, isRefresh: true)
            }
            pane.expectParentRow("seed \(seed), step \(step)")
            let listed = expected.filter { pane.controller.dataSource.row(of: $0) != nil }
            #expect(pane.tab.selection.names == listed)
            #expect(Set(pane.selected.map(name)) == listed)
        }
        let kinds = Set(pane.applied.map { String("\($0.change)".prefix(5)) })
        #expect(kinds.isSuperset(of: ["inser", "refre", "reset"]))
    }

    @Test("A refresh rewrites the last entry, and removes the first and the last one", arguments: modes)
    func edges(mode: ViewMode) async throws {
        let folder = path("a", "b")
        let memory = InMemoryFileSystem()
        try await memory.createDirectory(path("a"))
        try await memory.createDirectory(folder)
        for letter in ["a", "b", "c", "d"] { try await memory.writeFile(folder.appending(letter), Data()) }
        let pane = Pane(mode)
        defer { pane.close() }
        pane.tab.foldersFirst = false
        await pane.read(memory, isRefresh: false)
        let icon = pane.icon(4)

        // Another icon and another size.
        try await memory.remove(folder.appending("d"))
        try await memory.createDirectory(folder.appending("d"))
        await pane.read(memory, isRefresh: true)
        let isUpdated = pane.applied.contains {
            if case .refreshed(_, _, let updated) = $0.change { updated.contains(3) } else { false }
        }
        #expect(isUpdated)
        #expect(pane.text(4) == "d")
        #expect(pane.icon(4) !== icon)
        if mode == .list {
            #expect(
                pane.cell(.size, 4)?.content?.text == ListText().text(for: .size, of: pane.tab.listing.rows.entries[3]))
        }
        pane.tab.selection.focusRow = name("d")
        await updated()
        #expect(pane.rings == [4])
        if let icons = pane.controller as? IconViewController {
            // AppKit makes items some time before they show.
            let item = IconItem()
            icons.collectionView(
                pane.grid, willDisplay: item, forRepresentedObjectAt: IndexPath(item: 4, section: 0))
            #expect(item.icon.content?.name == "d")
        }

        try await memory.remove(folder.appending("a"))
        try await memory.remove(folder.appending("d"))
        await pane.read(memory, isRefresh: true)
        #expect((0..<pane.rowCount).map(pane.text) == ["..", "b", "c"])
        pane.expectParentRow()
    }

    @Test("The setting can change between two batches, also while an update waits", arguments: modes, [false, true])
    func settingWhileLoading(mode: ViewMode, isShown: Bool) async {
        let pane = Pane(mode, hasRow: !isShown)
        defer { pane.close() }
        let source = ListingFileSystem(
            InMemoryFileSystem(),
            batches: [files(20..<30), files(0..<10), files(30..<40) + files(10..<15), files(40..<45)])
        pane.tab.listing.list(pane.tab.location.path, on: source)
        await pane.apply { source.release() }
        pane.select([name("00020"), name("00029")])
        await pane.setRow(isShown)
        #expect(pane.offset == (isShown ? 1 : 0))
        pane.expectShown(pane.tab.listing.rows)
        await pane.apply { source.release() }
        #expect(pane.selected == ["00020", "00029"])

        for next in [!isShown, isShown] {
            var isQueued = false
            // The task is made before the commit, so it runs before the view is woken.
            pane.tab.listing.beforeCommit = {
                pane.tab.listing.beforeCommit = nil
                Task {
                    let rows = pane.controller.dataSource.rows.order.count
                    pane.model.settings.showsParentFolderRow = next
                    pane.controller.showParentRow()
                    isQueued = pane.tab.listing.entries.count > rows && pane.rowCount == rows + (next ? 1 : 0)
                }
            }
            await pane.apply { source.release() }
            #expect(isQueued, "Nothing was queued")
            #expect(pane.offset == (next ? 1 : 0))
            pane.expectShown(pane.tab.listing.rows)
            #expect(pane.selected == ["00020", "00029"])
        }
        #expect(pane.rowCount == 40 + pane.offset)
    }

    // MARK: - The setting

    @Test("Switching the row on and off keeps the selection and the scroll position", arguments: modes, [1, 3, 3_000])
    func setting(mode: ViewMode, selected: Int) async throws {
        let pane = Pane(mode, hasRow: false)
        defer { pane.close() }
        await pane.load(files(0..<3_000))
        let names = Set(pane.tab.listing.rows.names[1_400...].prefix(selected))
        pane.select(selected == 3_000 ? Set(pane.tab.listing.rows.names) : names)
        let selection = pane.tab.selection
        let updates = pane.applied.count

        for isShown in [true, false] {
            await pane.setRow(isShown)
            #expect(pane.offset == (isShown ? 1 : 0))
            #expect(abs(pane.top) < 0.5)
            #expect(pane.text(0) == (isShown ? ".." : "00000"))
            #expect(pane.tab.scrollAnchor == nil)
            #expect(pane.tab.selection == selection)
            pane.expectShown(pane.tab.listing.rows, "at the top")
        }

        pane.scroll(to: 1_500, offset: 7)
        for isShown in [true, false, true] {
            let name = pane.controller.dataSource.entry(at: pane.topRow).name
            let row = try #require(pane.controller.dataSource.row(of: name))
            let offset = pane.content.frame(ofRow: row).minY - pane.top
            await pane.setRow(isShown)
            let moved = try #require(pane.controller.dataSource.row(of: name))
            #expect(moved != row)
            #expect(abs(pane.content.frame(ofRow: moved).minY - pane.top - offset) < 0.5)
            #expect(pane.tab.scrollAnchor == pane.controller.dataSource.entry(at: pane.topRow).name)
            #expect(pane.tab.selection == selection)
            pane.expectShown(pane.tab.listing.rows, "in the middle")
        }
        #expect(pane.applied.count == updates, "nothing was listed")
    }

    @Test("A list that is scrolled by less than the row has no scroll anchor")
    func anchorOfParentRow() async {
        let pane = Pane(.list)
        defer { pane.close() }
        await pane.load(files(0..<300))
        pane.scroll(to: 0, offset: 10)
        #expect(pane.top > 0.5)
        #expect(pane.tab.scrollAnchor == nil)
        pane.scroll(to: 1)
        #expect(pane.tab.scrollAnchor == name("00000"))
    }

    @Test("In the icon view the line with the row stays at the top when the size changes")
    func sizeAtTop() async {
        let pane = Pane(.icons)
        defer { pane.close() }
        await pane.load(files(0..<900))
        pane.model.iconSize = 128
        await pane.wait { pane.content.frame(ofRow: 0).height > 140 }
        pane.scroll(to: 0, offset: 120)
        #expect(pane.topRow == 0)
        pane.model.iconSize = 48
        await pane.wait { pane.content.frame(ofRow: 0).height < 140 }
        #expect(pane.topRow == 0)
        #expect(pane.tab.scrollAnchor == nil)
    }

    // MARK: - Keys

    @Test("Up from the first item reaches the row, and down goes back", arguments: modes)
    func arrows(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.press(.down)
        #expect(pane.selected == ["a"])
        #expect(pane.rings.isEmpty)
        for _ in 0..<2 {
            pane.press(.up)
            pane.expectAtParentRow()
        }
        // To the item right below.
        pane.press(.down)
        #expect(pane.selected == [pane.text(mode == .icons ? pane.tab.iconsInLine : 1)])
        #expect(pane.rings.isEmpty)
        await updated()
        #expect(pane.rings.isEmpty)
    }

    @Test("In the icon view the left arrow and up from the item right below reach the row")
    func gridArrows() async {
        let pane = await pane(.icons)
        defer { pane.close() }
        pane.press(.down)
        pane.press(.left)
        pane.expectAtParentRow("left")
        pane.press(.right)
        #expect(pane.selected == ["a"])
        pane.select([name(pane.text(pane.tab.iconsInLine)!)])
        pane.press(.up)
        pane.expectAtParentRow("up")
    }

    @Test("In an empty folder either arrow reaches the row, and a new selection leaves it", arguments: modes)
    func arrowsInEmptyFolder(mode: ViewMode) async {
        for key in [TestKey.up, .down] {
            let pane = await pane(mode, "")
            defer { pane.close() }
            #expect(pane.rings.isEmpty)
            pane.press(key)
            pane.expectAtParentRow()
            pane.tab.isAtParentRow = false
            await updated()
            #expect(pane.rings.isEmpty)
            pane.tab.isAtParentRow = true
            await updated()
            pane.expectAtParentRow()
        }
    }

    @Test("The row scrolls into view when the keys reach it, and stays there when others arrive", arguments: modes)
    func scrollsIntoView(mode: ViewMode) async {
        let pane = Pane(mode)
        defer { pane.close() }
        let source = ListingFileSystem(InMemoryFileSystem(), batches: [files(100..<900), files(0..<100)])
        pane.tab.listing.list(pane.tab.location.path, on: source)
        await pane.apply { source.release() }
        pane.press(.down)
        pane.scroll(to: 700)
        #expect(pane.rings.isEmpty)
        pane.press(.up)
        pane.expectAtParentRow()
        #expect(pane.tab.scrollAnchor == nil)
        await pane.apply { source.release() }
        #expect(abs(pane.top) < 0.5)
        pane.expectAtParentRow()
    }

    @Test("Only the active pane shows the ring, and a reused view has it only at the row", arguments: modes)
    func ring(mode: ViewMode) async {
        let pane = Pane(mode)
        defer { pane.close() }
        await pane.load(files(0..<900))
        pane.click(0)
        pane.expectAtParentRow()
        pane.scroll(to: 800)
        #expect(pane.rings.isEmpty)
        pane.scroll(to: 0)
        #expect(pane.rings == [0])
        pane.model.activePane = .second
        await updated()
        #expect(pane.rings.isEmpty)
        pane.model.activePane = .first
        await updated()
        #expect(pane.rings == [0])

        pane.tab.selection.focusRow = name("00899")
        await updated()
        #expect(pane.rings == [900])
        pane.scroll(to: 0)
        #expect(pane.rings.isEmpty)
        pane.scroll(to: 900)
        #expect(pane.rings == [900])
    }

    @Test("Before the row is there, no file has its ring or its keys", arguments: modes)
    func flagWithoutRow(mode: ViewMode) async {
        let pane = Pane(mode, hasRow: false)
        defer { pane.close() }
        await pane.load(files("abc"))
        pane.model.settings.showsParentFolderRow = true
        pane.tab.goToParentRow()
        #expect(pane.model.isAtParentRow(pane.tab))
        pane.controller.followSelection()
        #expect(pane.rings.isEmpty)
        #expect(!pane.content.performKeyEquivalent(with: TestKey.return.event(in: pane.window)))
        #expect(pane.tab.location.path == path("a", "b"))
        await updated()
        pane.expectAtParentRow()
    }

    @Test("Return, Enter and ⌘↓ at the row go to the enclosing folder", arguments: modes)
    func keysGoUp(mode: ViewMode) async {
        for (key, flags) in [(.return, []), (.enter, []), (.down, .command)] as [(TestKey, NSEvent.ModifierFlags)] {
            let pane = await pane(mode)
            defer { pane.close() }
            pane.press(.down)
            pane.press(key, flags)
            #expect(pane.tab.location.path == path("a", "b"))
            pane.press(.up)
            pane.press(key, flags)
            pane.expectWentUp("\(key)")
            await pane.load([Entry(name: name("b"), kind: .directory, isHidden: false, backendSpecific: [:])])
            #expect(pane.selected == ["b"])
            #expect(pane.rings.isEmpty)
        }
    }

    @Test("The row takes Return before a menu does, and only while the keyboard is there", arguments: modes)
    func returnBeforeMenus(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        let event = TestKey.return.event(in: pane.window)
        pane.press(.down)
        #expect(!pane.content.performKeyEquivalent(with: event))
        pane.press(.up)
        #expect(!pane.content.performKeyEquivalent(with: TestKey.return.event(.option, in: pane.window)))
        // The key is for the other pane as soon as that is the active one.
        pane.model.activePane = .second
        #expect(!pane.content.performKeyEquivalent(with: event))
        pane.model.activePane = .first
        #expect(pane.content.performKeyEquivalent(with: event))
        pane.expectWentUp()
    }

    @Test("Select All and typing leave the row out", arguments: modes)
    func selectAllAndTyping(mode: ViewMode) async {
        let pane = await pane(mode, "abc")
        defer { pane.close() }
        func quickLook() -> [String?] {
            let items = PreviewList(of: pane.tab)
            return (0..<items.count).map { items.url(at: $0)?.path }
        }
        pane.press(.text("a"), .command)
        #expect(pane.selected == ["a", "b", "c"])
        #expect(pane.content.shownSelectedRows == [1, 2, 3])
        #expect(quickLook() == ["/a/b/a", "/a/b/b", "/a/b/c"])
        pane.press(.text("b"))
        #expect(pane.selected == ["b"])
        pane.click(0)
        for text in [".", "."] {
            pane.press(.text(text))
            pane.expectAtParentRow()
        }
        #expect(quickLook() == ["/a/b"], "the folder, as without a selection")
    }

    // MARK: - Mouse

    @Test("A click on the row empties the selection, and with ⌘ or ⇧ leaves it", arguments: modes)
    func click(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.select([name("b"), name("d")])
        for flags in [NSEvent.ModifierFlags.command, .shift] {
            for count in 1...2 {
                pane.click(0, flags, count: count)
                #expect(pane.selected == ["b", "d"])
                #expect(pane.rings.isEmpty)
                #expect(pane.tab.location.path == path("a", "b"))
            }
        }
        pane.window.makeFirstResponder(nil)
        pane.click(0)
        #expect(pane.window.firstResponder === pane.content)
        pane.expectAtParentRow()
        #expect(pane.tab.location.path == path("a", "b"))
    }

    @Test("A double-click goes up, and in a pane that is not active only there", arguments: modes, [true, false])
    func doubleClick(mode: ViewMode, isActive: Bool) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.model.activePane = isActive ? .first : .second
        let other = pane.other.location
        pane.click(0)
        pane.click(0, count: 2)
        pane.expectWentUp()
        #expect(pane.other.location == other)
        // The view still shows the old rows.
        pane.click(0)
        pane.expectWentUp()
        await updated()
        #expect(pane.rowCount == 1)
    }

    @Test("A second double-click right after the first goes up again, a third click does nothing", arguments: modes)
    func quickDoubleClicks(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.click(0)
        pane.click(0, count: 2)
        await pane.load([Entry(name: name("b"), kind: .directory, isHidden: false, backendSpecific: [:])])
        // The row is under the pointer again, and AppKit goes on counting.
        pane.click(0, count: 3)
        #expect(pane.selected == ["b"])
        #expect(pane.rings.isEmpty)
        pane.expectWentUp("after three clicks")
        pane.click(0, count: 4)
        #expect(pane.tab.location.path == path())
        #expect(pane.tab.selection.names == [name("a")])
    }

    @Test("A click on an item or beside the items takes the keyboard from the row", arguments: modes)
    func clickElsewhere(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            await Self.clickElsewhere(mode)
            exit(finished)
        }
    }

    private static func clickElsewhere(_ mode: ViewMode) async {
        let pane = Pane(mode)
        await pane.load(files("abc"))
        let empty = pane.content.convert(NSPoint(x: 40, y: pane.content.bounds.maxY - 10), to: nil)
        for (place, selected) in [(empty, []), (pane.place(of: 2), ["b"])] {
            pane.click(0)
            pane.expectAtParentRow()
            pane.drag(from: place, over: [], .command)
            #expect(pane.rings == (selected.isEmpty ? [0] : []))
            pane.click(0)
            pane.drag(from: place, over: [])
            #expect(pane.selected == selected)
            #expect(pane.rings.isEmpty)
            #expect(!pane.tab.isAtParentRow)
        }
        pane.close()
    }

    @Test("A drag over the row does not select it")
    func drag() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            await Self.dragInList()
            await Self.dragInIcons()
            exit(finished)
        }
    }

    private static func dragInList() async {
        let pane = Pane(.list)
        await pane.load(files("abcde"))
        pane.drag(from: pane.place(of: 3), over: [2, 1, 0].map(pane.place))
        #expect(pane.selected == ["a", "b", "c"])
        pane.select([name("d")])
        pane.drag(from: pane.place(of: 2), over: [1, 0].map(pane.place), .shift)
        #expect(pane.selected == ["a", "b", "c", "d"])
        #expect(pane.tab.selection.anchor == name("d"))
        pane.close()
    }

    private static func dragInIcons() async {
        let pane = Pane(.icons)
        await pane.load(files("abcde"))
        let start = pane.content.convert(NSPoint(x: 2, y: 2), to: nil)
        let end = pane.place(of: 1)
        // The grid does not wait for the next event, as the table does.
        pane.content.mouseDown(with: mouse(.leftMouseDown, at: start, in: pane.window))
        for place in [pane.place(of: 0), end] {
            pane.content.mouseDragged(with: mouse(.leftMouseDragged, at: place, in: pane.window))
        }
        #expect(pane.grid.iconItem(at: 0)?.icon.isSelected == false, "while the frame is drawn")
        #expect(pane.grid.iconItem(at: 1)?.icon.isSelected == true, "while the frame is drawn")
        pane.content.mouseUp(with: mouse(.leftMouseUp, at: end, in: pane.window))
        #expect(pane.selected == ["a"])
        #expect(pane.grid.iconItem(at: 0)?.icon.isSelected == false)
        pane.close()
    }

    @Test("Whatever proposes a selection in the list, the row is not in it")
    func proposedSelection() async {
        let pane = await pane(.list, "abc")
        defer { pane.close() }
        let list = pane.controller as! ListViewController
        #expect(list.tableView(pane.table, selectionIndexesForProposedSelection: [0, 1, 2]) == [1, 2])
        #expect(list.tableView(pane.table, selectionIndexesForProposedSelection: [0]) == [])
        #expect(list.tableView(pane.table, selectionIndexesForProposedSelection: [3]) == [3])

        // As VoiceOver does.
        let read = NSSelectorFromString("accessibilityAttributeValue:")
        let write = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        let rows = pane.table.perform(read, with: "AXRows")?.takeUnretainedValue() as? [NSObject] ?? []
        #expect(rows.count == 4)
        for (chosen, selected) in [(rows.prefix(2), ["a"]), (rows.suffix(1), ["c"]), (rows.prefix(1), [])] {
            pane.table.perform(write, with: Array(chosen) as NSArray, with: "AXSelectedRows")
            #expect(pane.content.shownSelectedRows.contains(0) == false)
            #expect(pane.selected == selected)
        }
    }

    @Test("The icon view leaves the row out of a selection too")
    func proposedItems() async {
        let pane = await pane(.icons, "abc")
        defer { pane.close() }
        let paths = Set((0..<3).map { IndexPath(item: $0, section: 0) })
        let allowed = pane.grid.delegate?.collectionView?(pane.grid, shouldSelectItemsAt: paths)
        #expect(allowed.map { $0.map(\.item).sorted() } == [1, 2])
    }

    // MARK: - The lower edge

    /// As AppKit has placed the row.
    private func edge(_ pane: Pane) -> CGFloat {
        pane.content.convert(pane.content.frame(ofRow: 0), to: pane.controller.scrollView).maxY
    }

    @Test("The lower edge of the row follows every change of the sizes and of the setting", arguments: modes)
    func lowerEdge(mode: ViewMode) async {
        let pane = await pane(mode, "")
        defer { pane.close() }
        var told: [CGFloat?] = []
        pane.controller.onRowsChange = { told.append(pane.controller.parentRowBottom) }
        #expect(pane.controller.parentRowBottom == edge(pane))
        #expect(edge(pane) > 24)

        func expectTold(_ change: () -> Void, _ comment: Comment, isMoved: Bool = true) async {
            let old = pane.controller.parentRowBottom
            told = []
            change()
            await pane.wait { !told.isEmpty && (!isMoved || told.last != old) }
            #expect(told.last == edge(pane), comment)
        }
        if mode == .list {
            await expectTold({ pane.model.density = .comfortable }, "density")
        } else {
            await expectTold({ pane.model.iconSize = 96 }, "icon size")
        }
        await expectTold({ pane.model.listTextSize = 18 }, "text size")
        await expectTold({ pane.window.setContentSize(NSSize(width: 500, height: 400)) }, "width", isMoved: false)

        told = []
        await pane.setRow(false)
        #expect(told.last == .some(nil))
        #expect(!told.isEmpty)
        await expectTold({ pane.model.settings.showsParentFolderRow = true }, "setting")
    }

    @Test("Without the row nobody hears of a change of the sizes", arguments: modes)
    func quietWithoutRow(mode: ViewMode) async {
        let pane = Pane(mode, hasRow: false)
        defer { pane.close() }
        await pane.load(files("abc"))
        #expect(pane.controller.parentRowBottom == nil)
        var calls = 0
        pane.controller.onRowsChange = { calls += 1 }
        let height = pane.content.frame(ofRow: 0).height
        pane.model.density = .comfortable
        pane.model.listTextSize = 18
        await pane.wait { pane.content.frame(ofRow: 0).height != height }
        pane.window.setContentSize(NSSize(width: 500, height: 400))
        pane.window.update()
        await updated()
        #expect(calls == 0)
    }
}
