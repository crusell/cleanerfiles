import AppCore
import AppKit
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import PaneUI

private func file(_ display: String, _ attributes: [String: String] = [:]) -> Entry {
    Entry(name: name(display), kind: .file, size: 1, isHidden: false, backendSpecific: attributes)
}

private func files(_ numbers: some Sequence<Int>) -> [Entry] {
    numbers.map { file(String(format: "%04d", $0)) }
}

/// An icon view in an off-screen window that follows a real `ListingModel`. Checks after every update that the grid has
/// the rows of that update.
@MainActor private final class Icons {
    let clock = ManualClock()
    let tab: TabModel
    let model: WindowModel
    let controller: IconViewController
    let window: OffscreenWindow
    private(set) var applied: [ListingUpdate] = []

    var grid: IconGrid { controller.grid }

    init(
        at location: Location = Location(fileSystem: .local, path: .root),
        icons: LocalIcons = LocalIcons { _ in nil }, thumbnails: LocalIcons = LocalIcons { _ in nil }
    ) {
        tab = TabModel(location: location, listing: ListingModel(clock: clock))
        tab.viewMode = .icons
        model = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: location)))
        controller = IconViewController(tab: tab, window: model, icons: icons, thumbnails: thumbnails)
        window = OffscreenWindow(showing: controller, size: NSSize(width: 700, height: 500))
        window.makeFirstResponder(controller.grid)
        controller.didApply = { [weak self] update in
            guard let self else { return }
            applied.append(update)
            expectShown(update.rows, "after \(update.change)")
        }
    }

    func close() { window.close() }

    /// The number of items, and the name and the place of each one that exists.
    func expectShown(_ rows: ListingRows, _ comment: Comment? = nil) {
        window.update()
        #expect(grid.numberOfItems(inSection: 0) == rows.order.count, comment)
        #expect(controller.dataSource.rows.order == rows.order, comment)
        let shown = grid.indexPathsForVisibleItems().map(\.item).sorted()
        #expect(shown.isEmpty == rows.order.isEmpty, comment)
        #expect(
            shown.map { grid.iconItem(at: $0)?.icon.content?.name } == shown.map { rows.names[$0].display }, comment)
    }

    func wait(until condition: @MainActor () -> Bool, at location: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition was not met in time", sourceLocation: location)
                return
            }
            clock.advance(by: .milliseconds(50))
            try? await Task.sleep(for: .milliseconds(1))
        }
        window.update()
    }

    func apply(
        _ action: () -> Void, until isLast: (ListingUpdate) -> Bool = { $0.change != .stateChanged },
        at location: SourceLocation = #_sourceLocation
    ) async {
        let count = applied.count
        action()
        await wait(until: { applied.dropFirst(count).contains(where: isLast) }, at: location)
    }

    func load(_ batches: [Entry]...) async {
        let source = ListingFileSystem(InMemoryFileSystem(), batches: batches)
        tab.listing.list(tab.location.path, on: source)
        for _ in batches { await apply { source.release() } }
        await apply({ source.release() }, until: { $0.state == .loaded })
    }

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        window.sendEvent(key.event(flags, in: window))
        window.update()
    }

    func click(_ row: Int, _ flags: NSEvent.ModifierFlags = [], count: Int = 1) {
        let frame = grid.frame(ofRow: row)
        let place = grid.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        grid.mouseDown(with: mouse(.leftMouseDown, at: place, in: window, clicks: count, flags))
        grid.mouseUp(with: mouse(.leftMouseUp, at: place, in: window, clicks: count, flags))
    }

    /// The selection of the grid, which must be that of the tab.
    var selected: [String] {
        let shown = grid.selectionIndexes.map { controller.dataSource.entry(at: $0).name }
        #expect(Set(shown) == tab.selection.names)
        for path in grid.indexPathsForVisibleItems() {
            #expect(grid.iconItem(at: path.item)?.icon.isSelected == grid.selectionIndexes.contains(path.item))
        }
        return shown.map(\.display)
    }

    func scroll(to row: Int) {
        let clip = controller.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: grid.frame(ofRow: row).minY))
        controller.scrollView.reflectScrolledClipView(clip)
        window.update()
    }

    var topRow: Int { grid.fileRows(in: controller.scrollView.contentView.bounds).lowerBound }
}

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_IconView {
    @Test("After any sequence of changes the grid has the items of the model in its order", arguments: 1...4)
    func changes(seed: UInt64) async throws {
        var generator = SeededGenerator(seed: seed)
        let icons = Icons()
        defer { icons.close() }
        let source = InMemoryFileSystem()
        var present = Set<Int>()
        for number in 0..<300 {
            present.insert(number)
            try await source.writeFile(path(String(format: "%04d", number)), Data(count: number))
        }
        await icons.apply(
            { icons.tab.listing.list(.root, on: source) }, until: { $0.state == .loaded && !$0.isRefreshing })
        icons.tab.selection.names = [name("0100"), name("0200")]
        await icons.wait { icons.grid.selectionIndexes.count == 2 }
        for _ in 0..<12 {
            switch Int.random(in: 0..<4, using: &generator) {
            case 0:
                for _ in 0..<30 {
                    let number = Int.random(in: 0..<1_000, using: &generator)
                    guard present.insert(number).inserted else { continue }
                    try await source.writeFile(path(String(format: "%04d", number)), Data(count: number))
                }
                await icons.apply({ icons.tab.listing.refresh() }, until: { !$0.isRefreshing })
            case 1:
                for number in present.shuffled(using: &generator).prefix(30) where ![100, 200].contains(number) {
                    present.remove(number)
                    try await source.remove(path(String(format: "%04d", number)))
                }
                await icons.apply({ icons.tab.listing.refresh() }, until: { !$0.isRefreshing })
            case 2:
                await icons.apply { icons.tab.sort.ascending.toggle() }
            default:
                icons.scroll(to: Int.random(in: 0..<present.count, using: &generator))
            }
            #expect(icons.grid.numberOfItems(inSection: 0) == present.count)
            #expect(Set(icons.selected) == ["0100", "0200"])
        }
    }

    @Test("Batches that arrive in between keep the selected names and the item at the top")
    func batches() async {
        let icons = Icons()
        defer { icons.close() }
        let source = ListingFileSystem(
            InMemoryFileSystem(),
            batches: [files(stride(from: 0, to: 400, by: 2)), files(stride(from: 1, to: 400, by: 2))])
        icons.tab.listing.list(.root, on: source)
        await icons.apply { source.release() }
        icons.tab.selection.names = [name("0010"), name("0011"), name("0300")]
        await icons.wait { icons.grid.selectionIndexes.count == 2 }
        icons.scroll(to: 100)
        let top = icons.controller.dataSource.entry(at: icons.topRow).name
        await icons.apply { source.release() }
        #expect(icons.selected == ["0010", "0011", "0300"])
        let row = icons.controller.dataSource.row(of: top)
        #expect(
            icons.grid.fileRows(in: icons.controller.scrollView.contentView.bounds).prefix(icons.tab.iconsInLine)
                .contains(row!))
    }

    @Test("An entry on a server or in iCloud starts no thumbnail, and one on the Mac does")
    func thumbnails() async throws {
        let asked = Recorder<String>()
        func thumbnails() -> LocalIcons {
            LocalIcons(thumbnail: { url, _ in
                asked.append(url.lastPathComponent)
                return NSImage(size: NSSize(width: 20, height: 10))
            })
        }
        let entries = [file("cloud.jpg", ["isDataless": "1"]), file("photo.jpg")]
        let server = Icons(at: Location(fileSystem: .connection(UUID()), path: .root), thumbnails: thumbnails())
        defer { server.close() }
        await server.load(entries)
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked.values.isEmpty)

        let local = Icons(thumbnails: thumbnails())
        defer { local.close() }
        await local.load(entries)
        await local.wait { local.grid.iconItem(at: 1)?.icon.content?.icon.size.width == 20 }
        #expect(asked.values == ["photo.jpg"])
    }

    @Test("Thumbnails are made for the visible items only, and a slow one holds up no other")
    func visibleThumbnails() async {
        let asked = Recorder<String>()
        let icons = Icons(
            thumbnails: LocalIcons(thumbnail: { url, _ in
                asked.append(url.lastPathComponent)
                if url.lastPathComponent == "0000" { try? await Task.sleep(for: .seconds(60)) }
                return NSImage(size: NSSize(width: 20, height: 10))
            }))
        defer { icons.close() }
        await icons.load(files(0..<1_000))
        let visible = icons.grid.fileRows(in: icons.grid.visibleRect)
        await icons.wait {
            visible.dropFirst().allSatisfy { icons.grid.iconItem(at: $0)?.icon.content?.icon.size.width == 20 }
        }
        #expect(asked.values.sorted() == files(visible).map(\.name.display))
    }

    @Test("A real picture shows its thumbnail within a second")
    func realThumbnail() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-icons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 200, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appending(path: "a.png"))
        let image = await LocalIcons.quickLookThumbnail(
            folder.appending(path: "a.png"), LocalIcons.Drawing(size: 64, scale: 2, appearance: .aqua))
        #expect(image?.size == NSSize(width: 64, height: 32))
    }

    @Test(
        "What is still wanted is not made anew, what has no thumbnail is asked for once, and the rest ends with the view"
    )
    func requests() async {
        let asked = Recorder<String>()
        let ended = Recorder<String>()
        var thumbnails: LocalIcons? = LocalIcons(thumbnail: { url, _ in
            asked.append(url.lastPathComponent)
            if url.lastPathComponent == "0000" { return nil }
            try? await Task.sleep(for: .seconds(60))
            ended.append(url.lastPathComponent)
            return nil
        })
        let drawing = LocalIcons.Drawing(size: 64, scale: 1, appearance: .aqua)
        func load(_ numbers: Range<Int>) { thumbnails?.load(files(numbers), in: .root, for: drawing) { _ in } }
        func wait(until condition: () -> Bool) async {
            while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        }
        load(0..<3)
        await wait { asked.values.count == 3 }
        try? await Task.sleep(for: .milliseconds(20))
        load(0..<2)
        await wait { ended.values == ["0002"] }
        load(0..<4)
        await wait { asked.values.count == 5 }
        #expect(asked.values.sorted() == ["0000", "0001", "0002", "0002", "0003"])
        thumbnails = nil
        await wait { ended.values.count == 4 }
        #expect(ended.values.sorted() == ["0001", "0002", "0002", "0003"])
    }

    @Test("Items that arrive above the focus row leave one ring, at its name")
    func ringAfterInsert() async throws {
        let icons = Icons()
        defer { icons.close() }
        let source = InMemoryFileSystem()
        for number in [2, 4, 6, 8] { try await source.writeFile(path("000\(number)"), Data()) }
        await icons.apply(
            { icons.tab.listing.list(.root, on: source) }, until: { $0.state == .loaded && !$0.isRefreshing })
        icons.tab.selection.focusRow = name("0004")
        await icons.wait { icons.grid.iconItem(at: 1)?.icon.isFocusRow == true }
        try await source.writeFile(path("0001"), Data())
        await icons.apply({ icons.tab.listing.refresh() }, until: { !$0.isRefreshing })
        icons.press(.down, .option)
        let rings = (0..<5).filter { icons.grid.iconItem(at: $0)?.icon.isFocusRow == true }
        #expect(rings.map { icons.controller.dataSource.entry(at: $0).name } == [icons.tab.selection.focusRow])
    }

    @Test("Thumbnails wait for the window, and another scale makes them anew")
    func scale() async {
        let asked = Recorder<CGFloat>()
        let thumbnails = LocalIcons(thumbnail: { _, drawing in
            asked.append(drawing.scale)
            return NSImage(size: NSSize(width: 1, height: 1))
        })
        let icons = Icons(thumbnails: thumbnails)
        defer { icons.close() }
        await icons.load(files(0..<1))
        await icons.wait { !asked.values.isEmpty }
        let before = asked.values.count
        let later = IconViewController(tab: icons.tab, window: icons.model, thumbnails: thumbnails)
        later.loadViewIfNeeded()
        later.loadIcons()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(asked.values.count == before)

        let entry = files(0..<1)
        for scale in [3.0, 4.0] {
            thumbnails.load(entry, in: .root, for: .init(size: 64, scale: scale, appearance: .aqua)) { _ in }
            #expect(thumbnails.cached(for: entry[0]) == nil)
            await icons.wait { thumbnails.cached(for: entry[0]) != nil }
        }
        #expect(asked.values.suffix(2) == [3, 4])
    }

    @Test("A new view of the tab, which is laid out only later, shows the same items at the top")
    func newView() async {
        let icons = Icons()
        defer { icons.close() }
        icons.window.setContentSize(NSSize(width: 500, height: 500))
        await icons.load(files(0..<1_000))
        icons.scroll(to: 400)
        let top = icons.topRow
        #expect(top > 390)
        for _ in 0..<3 {
            let later = IconViewController(tab: icons.tab, window: icons.model)
            let window = OffscreenWindow(showing: later, size: NSSize(width: 500, height: 500))
            defer { window.close() }
            #expect(later.grid.fileRows(in: later.scrollView.contentView.bounds).lowerBound == top)
            #expect(icons.tab.scrollAnchor == icons.controller.dataSource.entry(at: top).name)
        }
    }

    @Test("A scroll bar that takes a place of its own leaves the number of items in a line right")
    func scrollBar() async {
        let icons = Icons()
        defer { icons.close() }
        icons.controller.scrollView.scrollerStyle = .legacy
        // Five items fit without the bar, and four with it.
        icons.window.setContentSize(NSSize(width: 600, height: 500))
        icons.window.update()
        #expect(icons.tab.iconsInLine == 5)
        await icons.load(files(0..<1_000))
        #expect(icons.grid.bounds.width < 600)
        #expect(icons.grid.frame(ofRow: 4).minY > icons.grid.frame(ofRow: 0).minY)
        #expect(icons.controller.isLaidOut)
        #expect(icons.tab.iconsInLine == 4)
        icons.scroll(to: 400)
        #expect(icons.tab.scrollAnchor == name("0400"))
    }

    @Test("A resize while the folder is read does not lose the item to scroll to")
    func resizeWhileLoading() async {
        let icons = Icons()
        defer { icons.close() }
        let source = ListingFileSystem(InMemoryFileSystem(), batches: [files(0..<410), files(410..<1_000)])
        icons.tab.navigate(to: Location(fileSystem: .local, path: path("a")))
        icons.tab.scrollAnchor = name("0400")
        icons.tab.listing.list(path("a"), on: source)
        await icons.apply { source.release() }
        icons.window.setContentSize(NSSize(width: 480, height: 500))
        icons.window.update()
        #expect(icons.tab.scrollAnchor == name("0400"))
        await icons.apply { source.release() }
        await icons.apply({ source.release() }, until: { $0.state == .loaded })
        let clip = icons.controller.scrollView.contentView.bounds
        #expect(abs(icons.grid.frame(ofRow: 400).minY - clip.minY) < 1)
    }

    @Test("While the mouse draws a frame, the items look as they will be")
    func highlight() async throws {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<3))
        let item = try #require(icons.grid.iconItem(at: 0))
        item.highlightState = .forSelection
        #expect(item.icon.isSelected)
        item.highlightState = .none
        #expect(!item.icon.isSelected)
        icons.click(0)
        item.highlightState = .forDeselection
        #expect(!item.icon.isSelected)
        item.highlightState = .none
        #expect(item.icon.isSelected)
    }

    @Test("A click on an item gives the grid the focus")
    func clickTakesFocus() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<3))
        icons.window.makeFirstResponder(nil)
        icons.click(1)
        #expect(icons.window.firstResponder === icons.grid)
    }

    // MARK: - Keys and clicks

    @Test("The arrows move by one item in a line and by a line up and down")
    func arrows() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<20))
        let line = icons.tab.iconsInLine
        // As laid out by AppKit.
        #expect(icons.grid.frame(ofRow: line - 1).minY == icons.grid.frame(ofRow: 0).minY)
        #expect(icons.grid.frame(ofRow: line).minY > icons.grid.frame(ofRow: 0).minY)
        #expect(line == 5)
        for (key, flags, expected) in [
            (.right, [], [0]), (.right, [], [1]), (.down, [], [6]), (.left, [], [5]), (.up, [], [0]), (.up, [], [0]),
            (.down, .shift, [0, 1, 2, 3, 4, 5]), (.right, .shift, [0, 1, 2, 3, 4, 5, 6]), (.up, .shift, [0, 1]),
        ] as [(TestKey, NSEvent.ModifierFlags, [Int])] {
            icons.press(key, flags)
            #expect(icons.selected == files(expected).map(\.name.display), "\(key)")
        }
        icons.tab.selection.select(name("0007"))
        icons.press(.down, .option)
        icons.press(.right, .option)
        #expect(icons.tab.selection.focusRow == name("0013"))
        #expect(icons.grid.iconItem(at: 13)?.icon.isFocusRow == true)
        #expect(icons.grid.iconItem(at: 12)?.icon.isFocusRow == false)
        #expect(icons.selected == ["0007"])
    }

    @Test("Down goes to the last item when there is none right below, and stays in the last line")
    func lastLine() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<12))
        icons.click(8)
        icons.press(.down)
        #expect(icons.selected == ["0011"])
        icons.click(10)
        icons.press(.down)
        #expect(icons.selected == ["0010"])
    }

    @Test("A click selects, ⇧ extends, ⌘ toggles, and a double-click opens")
    func clicks() async {
        let icons = Icons()
        defer { icons.close() }
        let folder = Entry(name: name("0000"), kind: .directory, isHidden: false, backendSpecific: [:])
        await icons.load([folder] + files(1..<20))
        icons.click(2)
        #expect(icons.selected == ["0002"])
        icons.click(5, .shift)
        #expect(icons.selected == ["0002", "0003", "0004", "0005"])
        icons.click(3, .shift)
        #expect(icons.selected == ["0002", "0003"])
        icons.click(7, .command)
        icons.click(2, .command)
        #expect(icons.selected == ["0003", "0007"])
        icons.click(0)
        #expect(icons.tab.location.path == .root)
        icons.click(0, count: 2)
        #expect(icons.tab.location.path == path("0000"))
    }

    @Test("Typing a name, ⌘A and the Edit actions work as in the list")
    func commands() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<900) + [file("zebra")])
        icons.press(.text("z"))
        #expect(icons.selected == ["zebra"])
        #expect(icons.grid.fileRows(in: icons.controller.scrollView.contentView.bounds).contains(900))
        icons.grid.selectAll(nil)
        #expect(icons.selected.count == 901)
        let copy = NSMenuItem(title: "", action: #selector(FileTable.copy(_:)), keyEquivalent: "")
        #expect(icons.grid.validateUserInterfaceItem(copy) == icons.model.state(of: .copy).isEnabled)
    }

    @Test("A selection that the grid makes itself, as VoiceOver does, reaches the tab")
    func selectionInGrid() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<20))
        icons.grid.selectionIndexes = [4]
        icons.controller.collectionView(icons.grid, didSelectItemsAt: [IndexPath(item: 4, section: 0)])
        #expect(icons.selected == ["0004"])
    }

    // MARK: - Sizes

    @Test("⌘+ and ⌘− change the size of the icons, and the item at the top stays there")
    func sizes() async {
        let icons = Icons()
        defer { icons.close() }
        await icons.load(files(0..<500))
        icons.scroll(to: 200)
        let top = icons.topRow
        for (command, size) in [(.bigger, 96), (.bigger, 128), (.bigger, 128), (.smaller, 96)] as [(Command, Int)] {
            icons.model.perform(command)
            await icons.wait { icons.grid.iconItem(at: icons.topRow)?.icon.frame.width ?? 0 > CGFloat(size) }
            #expect(icons.model.iconSize == size)
            #expect(icons.model.listTextSize == 13)
            let line = icons.topRow..<icons.topRow + icons.tab.iconsInLine
            #expect(line.contains(top))
            #expect(icons.grid.frame(ofRow: icons.tab.iconsInLine).minY > icons.grid.frame(ofRow: 0).minY)
            #expect(icons.grid.frame(ofRow: icons.tab.iconsInLine - 1).minY == icons.grid.frame(ofRow: 0).minY)
        }
    }

    @Test("A long name has two lines, and the second one keeps the end")
    func names() {
        let font = NSFont.systemFont(ofSize: 12)
        #expect(IconItemView.lines(of: "short.txt", font: font, width: 90) == ["short.txt"])
        let long = "a rather long name of a file that needs three lines.txt"
        let lines = IconItemView.lines(of: long, font: font, width: 90)
        #expect(lines.count == 2)
        #expect(lines.joined(separator: " ") == long)
        #expect(IconItemView.lines(of: String(repeating: "x", count: 60), font: font, width: 90).count == 2)
    }
}
