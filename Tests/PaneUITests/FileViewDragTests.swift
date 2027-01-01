import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

private let modes = fileViewModes + [.icons]

/// The session of a drag that does not take place. AppKit has none for it, and its own pasteboard is that of real drags.
private final class SessionDouble: NSDraggingSession {
    @MainActor private static var kept: [SessionDouble] = []
    private var pasteboard: NSPasteboard?
    private var formation = NSDraggingFormation.default

    /// Kept for ever, because AppKit would end the drag with it.
    @MainActor static func make(_ pasteboard: TestPasteboard) -> SessionDouble {
        let session = SessionDouble()
        session.pasteboard = pasteboard.board
        kept.append(session)
        return session
    }

    override var draggingSequenceNumber: Int { 77 }
    override var draggingPasteboard: NSPasteboard { pasteboard! }
    override var draggingFormation: NSDraggingFormation {
        get { formation }
        set { formation = newValue }
    }
}

/// Takes the drags that the file view of the app begins, and begins none.
@MainActor private final class Drags {
    struct Drag {
        let items: [NSDraggingItem]
        /// As they are written.
        let locations: [Location]
        /// When it began.
        let selection: [String]
        let session: SessionDouble
    }

    private(set) var all: [Drag] = []
    private let pasteboard = TestPasteboard()

    init(of view: FileViewController? = nil, in app: FileCommandApp) {
        (view ?? app.fileView).content.actions.beginDrag = { [unowned self, unowned app] items, source in
            let session = SessionDouble.make(pasteboard)
            all.append(
                Drag(
                    items: items, locations: items.compactMap(Self.location), selection: app.selected, session: session
                ))
            // What the session tells its source, which a table hands on to its data source.
            if source is NSTableView { source.draggingSession?(session, willBeginAt: .zero) }
            return session
        }
    }

    private static func location(_ item: NSDraggingItem) -> Location? {
        let data = (item.item as? DraggedItemWriter)?.pasteboardPropertyList(forType: .cleanerLocation) as? Data
        return data.flatMap { DropSource(privateData: $0) }?.location
    }
}

extension FileCommandApp {
    /// What the view shows as selected, in display order.
    fileprivate var selected: [String] {
        fileView.content.shownSelectedRows.map { fileView.dataSource.entry(at: $0).name.display }
    }

    fileprivate func left(_ names: [String]) -> [Location] { names.map { location("left", $0) } }

    /// The middle of a row, or the icon of an item, in the window.
    fileprivate func point(onRow row: Int, of view: FileViewController? = nil) -> NSPoint {
        let content = (view ?? fileView).content
        let frame = content.frame(ofRow: row)
        return content.convert(NSPoint(x: frame.minX + min(60, frame.width / 2), y: frame.midY), to: nil)
    }

    fileprivate func point(on name: String) throws -> NSPoint { point(onRow: try #require(row(of: name))) }

    /// Near the bottom of the view, where no row is.
    fileprivate var emptyPoint: NSPoint {
        let clip = fileView.scrollView.contentView
        return clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.maxY - 20), to: nil)
    }

    /// Puts the mouse down here as the window server would, then sends `following`, and returns what is selected while
    /// the button is down. Only in an exit test.
    fileprivate func press(
        _ point: NSPoint, clicks: Int = 1, _ flags: NSEvent.ModifierFlags = [], then following: [NSEvent]
    ) -> [String] {
        fileView.modifierFlags = { flags }
        var whileDown: [String] = []
        let down = mouse(.leftMouseDown, at: point, in: window, clicks: clicks, flags)
        click(following: []) {
            // A table waits for the next event in a loop of its own, and the icon view returns.
            let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.eventTracking.rawValue] as CFArray
            CFRunLoopPerformBlock(CFRunLoopGetMain(), modes) {
                MainActor.assumeIsolated {
                    whileDown = self.selected
                    for event in following { NSApplication.shared.postEvent(event, atStart: false) }
                }
            }
            NSApplication.shared.sendEvent(down)
            while let event = NSApplication.shared.nextEvent(
                matching: .any, until: Date(timeIntervalSinceNow: 0.2), inMode: .default, dequeue: true)
            {
                NSApplication.shared.sendEvent(event)
            }
        }
        return whileDown
    }

    /// From one point to another, in steps that go past the distance at which a drag begins.
    fileprivate func drag(from start: NSPoint, to end: NSPoint, _ flags: NSEvent.ModifierFlags = []) -> [String] {
        let places = [1, 5, 15, 30].map { NSPoint(x: start.x + $0, y: start.y) } + [end]
        return press(
            start, flags,
            then: places.map { mouse(.leftMouseDragged, at: $0, in: window, flags) }
                + [mouse(.leftMouseUp, at: end, in: window, flags)])
    }

    /// The table drops the other rows only when the click cannot become a double-click.
    fileprivate func pump(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 20)
        while !condition(), Date() < deadline { CFRunLoopRunInMode(.defaultMode, 0.05, false) }
    }

    /// A drag from a view of this process.
    fileprivate func beganDrag(_ items: [Location]) -> FakeDraggingInfo {
        let info = FakeDraggingInfo(source: DragSourceDouble(), mask: [])
        pane.drops.began(items, sequenceNumber: info.draggingSequenceNumber, changeCount: 1)
        return info
    }

    /// Moves the drag to this point, and returns the view that has it and its answer. `view` is for a drag that is over the
    /// view already: a table lays its highlight over itself, which the system passes over, but not `hitTest`.
    fileprivate func hover(
        _ info: FakeDraggingInfo, at point: NSPoint, in view: NSView? = nil
    ) throws -> (view: NSView, NSDragOperation) {
        info.draggingLocation = point
        info.draggingDestinationWindow = window
        let view = try #require(view ?? dragDestination(at: point))
        _ = view.draggingEntered(info)
        return (view, view.draggingUpdated(info))
    }

    /// Drops what may be dropped, and returns the new jobs.
    fileprivate func drop(_ info: FakeDraggingInfo, at point: NSPoint) async throws -> [JobSpec] {
        let before = jobs.specs.count
        let (view, operation) = try hover(info, at: point)
        if operation != [] {
            #expect(view.prepareForDragOperation(info))
            #expect(view.performDragOperation(info))
            view.concludeDragOperation(info)
            try await wait { jobs.specs.count > before }
        } else {
            view.draggingExited(info)
        }
        view.draggingEnded(info)
        try await settle()
        return Array(jobs.specs.dropFirst(before))
    }

    fileprivate func move(_ items: [Location], to folder: Location) -> JobSpec {
        JobSpec(
            operation: .move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder),
            conflictPolicy: .ask, origin: .dragAndDrop)
    }

    /// Whether the item looks dimmed, and what VoiceOver reads for it.
    fileprivate func look(of name: String) -> (isDimmed: Bool?, spoken: String?) {
        guard let row = row(of: name) else { return (nil, nil) }
        if let grid = fileView.content as? IconGrid {
            let icon = grid.iconItem(at: row)?.icon
            return (icon?.content?.isDimmed, icon?.accessibilityLabel())
        }
        let cell = fileView.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ListCellView
        return (cell?.content?.isDimmed, cell?.accessibilityValue() as? String)
    }

    /// The items that the icon view shows as the target, and whether it has the ring around the view.
    fileprivate var iconTargets: (items: [Int], ring: Bool)? {
        guard let grid = fileView.content as? IconGrid else { return nil }
        let items = grid.indexPathsForVisibleItems().map(\.item).filter {
            grid.iconItem(at: $0)?.icon.isDropTarget == true
        }
        return (items, fileView.scrollView.subviews.contains { $0 is DropRingView })
    }
}

/// The clicks run in processes of their own, see `Unit_App_ListSelection`. They go through the window to the view.
@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(4)))
struct Unit_App_FileViewDrag {
    private static let items = ["a", "b", "c", "d", "folder/"]

    /// Runs this in an app with a to d and a folder in /left, and ends the process.
    private static func clicking(
        _ mode: ViewMode, _ body: @MainActor (FileCommandApp, Drags) async throws -> Void
    ) async throws -> Never {
        let app = try await FileCommandApp(items, mode: mode)
        try await body(app, Drags(in: app))
        app.close()
        exit(finished)
    }

    // MARK: - Dragging out

    @Test("A local item is written with both types, in any column", arguments: modes)
    func writers(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, parentRow: true)
        defer { app.close() }
        let pasteboard = TestPasteboard()
        for name in ["a", "folder"] {
            let writer = try #require(app.fileView.dragWriter(forRow: app.row(of: name)!))
            #expect(writer.writableTypes(for: pasteboard.board) == [.cleanerLocation, .fileURL])
            #expect(writer.pasteboardPropertyList(forType: .fileURL) as? String == "file:///left/\(name)")
        }
        #expect(app.fileView.dragWriter(forRow: 99) == nil)
        if let columns = app.pane.fileViewController as? ColumnViewController {
            let root = columns.columns[0].list
            try await app.wait { root.dataSource.rowCount == 2 }
            let writer = root.dragWriter(forRow: try #require(root.dataSource.row(of: name("right"))))
            #expect(writer?.pasteboardPropertyList(forType: .fileURL) as? String == "file:///right")
        } else {
            #expect(app.fileView.dataSource.hasParentRow)
            #expect(app.fileView.dragWriter(forRow: 0) == nil)
        }
    }

    @Test("Nothing is dragged while a name is edited", arguments: modes)
    func notWhileEditing(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode)
        defer { app.close() }
        await app.select("a")
        app.press(.return)
        try await app.wait { app.editors.count == 1 }
        for row in app.fileView.dataSource.allRows { #expect(app.fileView.dragWriter(forRow: row) == nil) }
        app.model.fileCommands.cancelRename()
        #expect(app.fileView.dragWriter(forRow: 0) != nil)
    }

    /// A column shows one folder for life.
    @Test(
        "Nothing of a folder that was left is dragged, and nothing is dropped on it",
        arguments: [ViewMode.list, .icons])
    func notWhileStale(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode)
        defer { app.close() }
        let info = app.beganDrag([app.location("right", "other")])
        let (point, view) = (try app.point(on: "folder"), app.fileView)
        app.left.navigate(to: app.location("right"))
        #expect(view.dragWriter(forRow: 0) == nil)
        info.draggingLocation = point
        #expect(view.content.draggingEntered(info) == [])
    }

    @Test("A result is dragged from where it was found")
    func results() async throws {
        let app = try await FileCommandApp(search: ["left/a"])
        defer { app.close() }
        app.left.search(for: "a")
        try await app.wait { app.left.showsResults && app.fileView.dataSource.rowCount == 1 }
        let writer = app.fileView.dragWriter(forRow: 0)
        #expect(writer?.pasteboardPropertyList(forType: .fileURL) as? String == "file:///left/a")
    }

    @Test(
        "A drag from one of several selected items drags all in display order and keeps them selected", arguments: modes
    )
    func dragsAll(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            try await Self.clicking(mode) { app, drags in
                await app.select("d", "folder", "b")
                let expected = app.shownNames(app.pane).filter(["b", "d", "folder"].contains)
                let whileDown = app.drag(from: try app.point(on: "d"), to: try app.point(on: "a"))
                #expect(whileDown == expected)
                let drag = try #require(drags.all.first)
                #expect(drags.all.count == 1)
                #expect(drag.locations == app.left(expected))
                #expect(drag.selection == expected && app.selected == expected)
                #expect(app.left.selection.names == Set(expected.map(name)))
                #expect(drag.session.draggingFormation == .stack)

                let own = try #require(app.model.pasteboard.ownDrag)
                #expect(own.sequenceNumber == 77)
                #expect(own.sources == app.left(expected).map(DropSource.location))
                let source: any NSDraggingSource =
                    app.fileView.content as? FileTable ?? app.fileView as! IconViewController
                for context in [NSDraggingContext.withinApplication, .outsideApplication] {
                    #expect(
                        source.draggingSession(drag.session, sourceOperationMaskFor: context) == [.copy, .move, .link])
                }
                #expect(source.ignoreModifierKeys?(for: drag.session) == true)
                source.draggingSession?(drag.session, endedAt: .zero, operation: [])
                #expect(app.model.pasteboard.ownDrag == nil)
            }
        }
    }

    @Test("A drag from an item that is not selected drags only that one", arguments: modes)
    func dragsOne(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            try await Self.clicking(mode) { app, drags in
                await app.select("a", "b")
                _ = app.drag(from: try app.point(on: "c"), to: try app.point(on: "folder"))
                #expect(drags.all.map(\.locations) == [app.left(["c"])])
                if mode == .icons { #expect(app.selected == ["c"]) }
            }
        }
    }

    @Test("A drag can begin in a column that is not the active one")
    func dragsFromOtherColumn() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            try await Self.clicking(.columns) { app, _ in
                let root = try #require(app.pane.fileViewController as? ColumnViewController).columns[0].list
                try await app.wait { root.table.numberOfRows == 2 }
                let drags = Drags(of: root, in: app)
                let row = try #require(root.dataSource.row(of: name("right")))
                let start = app.point(onRow: row, of: root)
                _ = app.drag(from: start, to: NSPoint(x: start.x + 60, y: start.y))
                #expect(drags.all.map(\.locations) == [[app.location("right")]])
                #expect(app.model.pasteboard.ownDrag?.sources == [.location(app.location("right"))])
            }
        }
    }

    @Test("A click on one of several selected items selects only that one, once the mouse is up", arguments: modes)
    func clickOnSelected(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            try await Self.clicking(mode) { app, drags in
                var selection = Selection(names: Set(["a", "b", "c"].map(name)), anchor: name("a"))
                // The click takes it away, which must not select anything.
                selection.focusRow = name("d")
                app.left.selection = selection
                await updated()
                let point = try app.point(on: "b")
                let whileDown = app.press(point, then: [mouse(.leftMouseUp, at: point, in: app.window)])
                #expect(whileDown == ["a", "b", "c"])
                app.pump { app.selected == ["b"] }
                #expect(app.selected == ["b"])
                #expect(app.left.selection == Selection(names: [name("b")], anchor: name("b")))
                #expect(drags.all.isEmpty)
            }
        }
    }

    @Test("A drag from empty space still selects, and drags nothing", arguments: modes)
    func frame(mode: ViewMode) async {
        await #expect(processExitsWith: .exitCode(finished)) { [mode = mode as ViewMode] in
            try await Self.clicking(mode) { app, drags in
                _ = app.drag(from: app.emptyPoint, to: try app.point(on: "b"))
                #expect(app.selected.contains("b"))
                #expect(drags.all.isEmpty)
            }
        }
    }

    @Test("A drag with ⌘ from one of several selected icons drags all of them")
    func dragsAllWithCommand() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            try await Self.clicking(.icons) { app, drags in
                await app.select("a", "b", "c")
                _ = app.drag(from: try app.point(on: "b"), to: app.emptyPoint, .command)
                #expect(drags.all.map(\.locations) == [app.left(["a", "b", "c"])])
                #expect(app.selected == ["a", "b", "c"])
            }
        }
    }

    @Test("⌘ takes a selected icon out once the mouse is up, and a double-click on one of several opens it")
    func otherClicks() async {
        await #expect(processExitsWith: .exitCode(finished)) {
            try await Self.clicking(.icons) { app, _ in
                await app.select("a", "b", "c")
                @MainActor func click(_ name: String, _ flags: NSEvent.ModifierFlags = [], clicks: Int = 1) throws
                    -> [String]
                {
                    let point = try app.point(on: name)
                    let up = mouse(.leftMouseUp, at: point, in: app.window, clicks: clicks, flags)
                    return app.press(point, clicks: clicks, flags, then: [up])
                }
                #expect(try click("b", .command) == ["a", "b", "c"])
                #expect(app.selected == ["a", "c"])
                #expect(try click("b", .command) == ["a", "b", "c"], "One that is not selected is at once")
                await app.select("a", "folder")
                _ = try click("folder")
                #expect(app.selected == ["folder"])
                _ = try click("folder", clicks: 2)
                #expect(app.left.location == app.location("left", "folder"))
            }
        }
    }

    @Test("Icons are dragged from where they are, and only those on the screen have a picture")
    func iconFrames() async throws {
        let app = try await FileCommandApp((0..<200).map { String(format: "%03d", $0) }, mode: .icons)
        defer { app.close() }
        let drags = Drags(in: app)
        let grid = try #require(app.fileView.content as? IconGrid)
        app.model.perform(.selectAll)
        await updated()
        grid.mouseDown(with: mouse(.leftMouseDown, at: app.point(onRow: 2), in: app.window))
        grid.onDrag?(NSPanGestureRecognizer())
        let drag = try #require(drags.all.first)
        #expect(drag.locations.count == 200 && app.selected.count == 200)
        let visible = grid.fileRows(in: grid.visibleRect)
        #expect(visible.count < 200)
        for (row, item) in drag.items.enumerated() {
            let (frame, place) = (item.draggingFrame, grid.frame(ofRow: row))
            #expect(frame.size == NSSize(width: 64, height: 64))
            #expect(abs(frame.midX - place.midX) <= 1 && frame.minY == place.minY + 12)
            let component = item.imageComponentsProvider?().first
            #expect((component != nil) == visible.contains(row), "\(row)")
            if let component {
                #expect(NSRect(origin: .zero, size: frame.size).contains(component.frame))
                #expect(component.contents as? NSImage === grid.iconItem(at: row)?.icon.content?.icon)
            }
        }
    }

    @Test("A drag that rests near the lower or upper edge of the icons scrolls them, and stops at the end")
    func scrollsAtEdge() async throws {
        let app = try await FileCommandApp((0..<200).map { String(format: "%03d", $0) }, mode: .icons)
        defer { app.close() }
        let (clip, info) = (app.fileView.scrollView.contentView, app.beganDrag([app.location("right", "other")]))
        func rest(at y: CGFloat, times: Int) {
            for _ in 0..<times {
                info.draggingLocation = clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.minY + y), to: nil)
                _ = app.fileView.content.draggingUpdated(info)
            }
        }
        let (start, height) = (clip.bounds.minY, clip.bounds.height)
        rest(at: height / 2, times: 5)
        #expect(clip.bounds.minY == start)
        rest(at: height - 5, times: 2)
        #expect(clip.bounds.minY == start + 40)
        rest(at: height - 5, times: 2_000)
        #expect(clip.bounds.maxY <= app.fileView.content.frame.maxY)
        rest(at: 5, times: 2_000)
        #expect(clip.bounds.minY == start)
    }

    @Test("A row is dragged as its icon", arguments: fileViewModes)
    func rowImage(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode)
        defer { app.close() }
        let table = app.fileView.table
        let cells = (0..<table.numberOfColumns).compactMap {
            table.view(atColumn: $0, row: 0, makeIfNecessary: true) as? ListCellView
        }
        #expect(cells.map(\.draggingImageComponents.count) == [1] + cells.dropFirst().map { _ in 0 })
        let component = try #require(cells[0].draggingImageComponents.first)
        #expect(component.contents as? NSImage === cells[0].content?.icon)
        #expect(cells[0].bounds.contains(component.frame))
    }

    @Test("The source of a drag stays until the drag ends, also when its view goes", arguments: modes)
    func sourceStays(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode)
        defer { app.close() }
        let pasteboard = TestPasteboard()
        let session = SessionDouble.make(pasteboard)
        weak var source: FileViewController?
        do {
            let view = app.fileView
            source = view
            view.dragBegan(session, rows: [0])
        }
        app.left.viewMode = mode == .icons ? .list : .icons
        try await app.wait { app.pane.fileViewController?.view.window != nil && app.fileView !== source }
        try await app.settle()
        #expect(source != nil)
        #expect(app.model.pasteboard.ownDrag != nil)
        source?.dragEnded(session)
        #expect(app.model.pasteboard.ownDrag == nil)
        try await app.wait { source == nil }
    }

    // MARK: - Dropping

    @Test("A folder takes the drop, and a file and empty space pass it to the folder of the view", arguments: modes)
    func targets(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, isOneVolume: true)
        defer { app.close() }
        let other = app.location("right", "other")
        let (left, folder) = (app.location("left"), app.location("left", "folder"))
        for (point, target) in [
            (try app.point(on: "folder"), folder), (try app.point(on: "b"), left), (app.emptyPoint, left),
        ] {
            let info = app.beganDrag([other])
            let (view, operation) = try app.hover(info, at: point)
            #expect(view === app.fileView.content && operation == .move)
            #expect(app.pane.statusBar.drop == .accepted(.move, count: 1, folder: target.path.name))
            if let shown = app.iconTargets {
                #expect(shown.items == (target == folder ? [app.row(of: "folder")!] : []))
                #expect(shown.ring == (target == left))
            }
            view.draggingExited(info)
            #expect(app.pane.statusBar.drop == nil)
            #expect(app.iconTargets?.items.isEmpty != false && app.iconTargets?.ring != true)
            #expect(try await app.drop(info, at: point) == [app.move([other], to: target)])
            #expect(app.pane.statusBar.drop == nil)
            #expect(app.iconTargets?.items.isEmpty != false && app.iconTargets?.ring != true)
        }
    }

    @Test("The parent row takes the drop into the enclosing folder", arguments: [ViewMode.list, .icons])
    func parentRow(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, parentRow: true, isOneVolume: true)
        defer { app.close() }
        try await app.wait { app.fileView.dataSource.hasParentRow }
        let a = app.location("left", "a")
        let specs = try await app.drop(app.beganDrag([a]), at: app.point(onRow: 0))
        #expect(specs == [app.move([a], to: Location(fileSystem: .local, path: .root))])
    }

    @Test("In column view the column under the pointer counts, and stays as active as it was")
    func otherColumn() async throws {
        let app = try await FileCommandApp(Self.items, mode: .columns, isOneVolume: true)
        defer { app.close() }
        let root = try #require(app.pane.fileViewController as? ColumnViewController).columns[0].list
        try await app.wait { root.table.numberOfRows == 2 }
        let row = try #require(root.dataSource.row(of: name("right")))
        let a = app.location("left", "a")
        let info = app.beganDrag([a])
        let (view, operation) = try app.hover(info, at: app.point(onRow: row, of: root))
        #expect(view === root.table && operation == .move)
        #expect(app.left.location == app.location("left") && !root.folder.isActive)
        #expect(
            try await app.drop(info, at: app.point(onRow: row, of: root)) == [app.move([a], to: app.location("right"))])
        #expect(app.left.location == app.location("left"))
    }

    @Test("In results only a folder takes a drop")
    func dropOnResults() async throws {
        let app = try await FileCommandApp(search: ["left/a"], isOneVolume: true)
        defer { app.close() }
        app.left.search(for: "a")
        try await app.wait { app.left.showsResults && app.fileView.dataSource.rowCount == 1 }
        app.left.listing.list(from: {
            AsyncThrowingStream { entries in
                entries.yield(
                    [(path("left", "a"), .file), (path("left", "folder"), .directory)].map {
                        (path: VFSPath, kind: Entry.Kind) in
                        Entry(name: FileName(resultAt: path), kind: kind, isHidden: false, backendSpecific: [:])
                    })
                entries.finish()
            }
        })
        try await app.wait { app.fileView.dataSource.rowCount == 2 && app.fileView.table.numberOfRows == 2 }
        let other = app.location("right", "other")
        let rows = app.fileView.dataSource.allRows
        let folder = try #require(rows.first { app.fileView.dataSource.entry(at: $0).isFolder })
        #expect(try app.hover(app.beganDrag([other]), at: app.point(onRow: 1 - folder)).1 == [])
        #expect(try app.hover(app.beganDrag([other]), at: app.emptyPoint).1 == [])
        #expect(
            try await app.drop(app.beganDrag([other]), at: app.point(onRow: folder))
                == [app.move([other], to: app.location("left", "folder"))])
    }

    @Test(
        "A drop on a dragged folder or into the same folder is refused, and nothing is shown as its target",
        arguments: modes)
    func refused(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, isOneVolume: true)
        defer { app.close() }
        let (a, folder) = (app.location("left", "a"), app.location("left", "folder"))
        for (items, point, refusal) in [
            ([a, folder], try app.point(on: "folder"), DropRefusal.intoItself), ([a], app.emptyPoint, .alreadyThere),
            ([a], try app.point(on: "b"), .alreadyThere),
        ] {
            #expect(try app.hover(app.beganDrag(items), at: point).1 == [])
            #expect(app.pane.statusBar.drop == .refused(refusal))
            #expect(app.iconTargets?.items.isEmpty != false && app.iconTargets?.ring != true)
            #expect(try await app.drop(app.beganDrag(items), at: point).isEmpty)
        }
    }

    @Test("A folder that takes no drop does not pass it to the folder that it is in", arguments: modes)
    func notPassedOn(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, isOneVolume: true)
        defer { app.close() }
        // The folder of the view would take this one.
        let inside = app.location("left", "folder", "x")
        let info = app.beganDrag([inside])
        #expect(try app.hover(info, at: try app.point(on: "folder")).1 == [])
        #expect(app.pane.statusBar.drop == .refused(.alreadyThere))
        #expect(app.iconTargets?.ring != true)
        #expect(try app.hover(info, at: try app.point(on: "b")).1 == .move)
    }

    @Test("A key that is pressed while the pointer rests changes the answer", arguments: modes)
    func keys(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, isOneVolume: true)
        defer { app.close() }
        let info = app.beganDrag([app.location("right", "other")])
        let (view, operation) = try app.hover(info, at: try app.point(on: "folder"))
        #expect(operation == .move)
        app.pane.drops.modifierFlags = { .option }
        #expect(view.draggingUpdated(info) == .copy)
    }

    @Test("A drop goes to the folder that was shown, also when the rows have changed since", arguments: modes)
    func rowsChange(mode: ViewMode) async throws {
        let app = try await FileCommandApp(Self.items, mode: mode, isOneVolume: true)
        defer { app.close() }
        let other = app.location("right", "other")
        let info = app.beganDrag([other])
        let (view, _) = try app.hover(info, at: try app.point(on: "folder"))
        let row = app.row(of: "folder")
        app.left.sort.ascending.toggle()
        app.left.foldersFirst.toggle()
        try await app.wait { app.row(of: "folder") != row }
        #expect(view.performDragOperation(info))
        try await app.wait { !app.jobs.specs.isEmpty }
        #expect(app.jobs.specs == [app.move([other], to: app.location("left", "folder"))])
    }

    @Test(
        "A folder opens under a drag after 0.6 s, and the pane is back when the drag is over", arguments: modes,
        [true, false])
    func springLoading(mode: ViewMode, drops: Bool) async throws {
        let clock = ManualClock()
        let app = try await FileCommandApp(Self.items, mode: mode, springClock: clock, isOneVolume: true)
        defer { app.close() }
        let (other, left, folder) = (
            app.location("right", "other"), app.location("left"), app.location("left", "folder")
        )
        let info = app.beganDrag([other])
        // A file does not open.
        let (view, _) = try app.hover(info, at: try app.point(on: "b"))
        try await app.settle()
        #expect(clock.sleeperCount == 0)
        _ = try app.hover(info, at: try app.point(on: "folder"), in: view)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(590))
        try await app.settle()
        #expect(app.left.location == left)
        clock.advance(by: .milliseconds(10))
        try await app.wait { app.left.location == folder && !app.fileView.isStale && app.shownNames(app.pane).isEmpty }
        app.window.update()
        if drops {
            #expect(try await app.drop(info, at: app.emptyPoint) == [app.move([other], to: folder)])
        } else {
            let (view, operation) = try app.hover(info, at: app.emptyPoint)
            #expect(operation == .move)
            view.draggingEnded(info)
        }
        #expect(app.left.location == left)
        try await app.wait { app.shownNames(app.pane).count == Self.items.count }
        #expect(app.jobs.specs.count == (drops ? 1 : 0))
    }

    // MARK: - Cut items

    @Test("Cut items are dimmed and spoken as cut until Esc", arguments: modes)
    func cut(mode: ViewMode) async throws {
        let board = TestPasteboard()
        let app = try await FileCommandApp(Self.items, mode: mode, pasteboard: SystemPasteboard(board.board))
        defer { app.close() }
        await app.select("a", "folder")
        app.model.perform(.cut)
        try await app.wait { app.look(of: "a").isDimmed == true }
        #expect(app.look(of: "a").spoken == "a, cut")
        #expect(app.look(of: "folder") == (true, "folder, cut"))
        #expect(app.look(of: "b") == (false, "b"))
        app.press(.escape)
        try await app.wait { app.look(of: "a").isDimmed == false }
        #expect(app.look(of: "a").spoken == "a")
        #expect(app.look(of: "folder") == (false, "folder"))
    }
}
