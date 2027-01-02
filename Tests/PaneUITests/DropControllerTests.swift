import AppKit
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// An opaque state view over an empty folder.
private final class StateChrome: PaneChromeProvider {
    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }
}

private let server = FileSystemID.connection(ConnectionID())

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_DropController {
    private func target(_ folder: Location, open: (@MainActor () -> Void)? = nil) -> DropTarget {
        DropTarget(folder: folder, id: folder, open: open)
    }

    private func status(_ app: FileCommandApp) -> String { app.pane.statusBar.label.stringValue }

    /// Drops, and returns the jobs after all that comes of it has come.
    private func drop(
        _ info: FakeDraggingInfo, on folder: Location, in app: FileCommandApp
    ) async throws -> [JobSpec] {
        let (before, drops) = (app.jobs.specs.count, app.pane.drops)
        #expect(drops.update(info, over: target(folder)) != [])
        #expect(drops.perform(info, on: target(folder)))
        try await app.wait { app.jobs.specs.count > before || app.model.fileCommands.prompt != nil }
        try await app.settle()
        return Array(app.jobs.specs.dropFirst(before))
    }

    // MARK: - The pasteboard

    @Test("The pasteboard has both types for a local item, and gives the items back")
    func systemPasteboard() throws {
        let test = TestPasteboard()
        let pasteboard = SystemPasteboard(test.board)
        let odd = Location(
            fileSystem: .local, path: try VFSPath(components: [name("50% #1 å"), FileName(raw: Data([0x61, 0xFF]))]))
        let remote = Location(fileSystem: server, path: path("b"))
        let before = pasteboard.changeCount
        let items = [odd, remote].map { DraggedLocation(location: $0, window: UUID()) }
        let written = pasteboard.write(items)
        #expect(written != before && written == pasteboard.changeCount)
        #expect(pasteboard.hasFiles)
        let types = try #require(test.board.pasteboardItems).map(\.types)
        // No promise: only a drag takes an item of a server to another app.
        #expect(types == [[.cleanerLocation, .fileURL], [.cleanerLocation, .string]])
        #expect(test.board.pasteboardItems?.last?.string(forType: .string) == "b")
        #expect(pasteboard.sources() == [.location(odd), .location(remote)])
        #expect(test.board.pasteboardItems?.first?.string(forType: .fileURL) == "file:///50%25%20%231%20%C3%A5/a%FF")
        #expect(pasteboard.changeCount == written)
    }

    @Test("The data of an item is made only when somebody asks")
    func writerIsLazy() {
        let writer = DraggedItemWriter(
            DraggedLocation(location: Location(fileSystem: .local, path: path("a")), window: UUID()))
        let board = TestPasteboard().board
        for type in writer.writableTypes(for: board) {
            #expect(writer.writingOptions(forType: type, pasteboard: board) == .promised)
            #expect(writer.pasteboardPropertyList(forType: type) != nil)
        }
    }

    @Test("Text and images are no files")
    func noFiles() {
        let test = TestPasteboard()
        let pasteboard = SystemPasteboard(test.board)
        #expect(!pasteboard.hasFiles)
        pasteboard.write(text: "/left/a")
        #expect(test.board.string(forType: .string) == "/left/a")
        #expect(!pasteboard.hasFiles && pasteboard.sources().isEmpty)
        test.write([[.png: Data([1]), .tiff: Data([2])]])
        #expect(!pasteboard.hasFiles && pasteboard.sources().isEmpty)
    }

    @Test("The private type comes before the file URL, and that before a promise")
    func order() async throws {
        let app = try await FileCommandApp(isOneVolume: true)
        defer { app.close() }
        let promise = PromiseDouble("p")
        app.pane.drops.promiseReceivers = { _ in [promise] }
        let (a, b, right) = (app.location("left", "a"), app.location("left", "b"), app.location("right"))
        let data = try #require(DraggedLocation(location: a, window: UUID()).pasteboardData)
        let url = Data("file:///left/b".utf8)

        let both = TestPasteboard()
        both.write([[.cleanerLocation: data, .fileURL: url]])
        #expect(try await drop(FakeDraggingInfo(both), on: right, in: app) == [moveOf([a], to: right)])
        // What does not parse is as if it were not there.
        let damaged = TestPasteboard()
        damaged.write([[.cleanerLocation: Data("{}".utf8), .fileURL: url]])
        #expect(try await drop(FakeDraggingInfo(damaged), on: right, in: app) == [moveOf([b], to: right)])
        #expect(!promise.isAsked)
    }

    @Test("A drag without anything usable is refused")
    func unusable() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let board = TestPasteboard()
        board.write([[.fileURL: Data("https://example.com/a".utf8)], [.cleanerLocation: Data("x".utf8)]])
        let info = FakeDraggingInfo(board)
        let right = target(app.location("right")) { Issue.record("Opened") }
        #expect(app.pane.drops.update(info, over: right) == [])
        #expect(status(app) == DropFeedback.refused(.notAvailable).text())
        #expect(!app.pane.drops.perform(info, on: right))
    }

    // MARK: - Operations

    @Test("The mask of another app limits what a drop does")
    func masks() async throws {
        let app = try await FileCommandApp(isOneVolume: true)
        defer { app.close() }
        let board = TestPasteboard()
        board.write(files: ["/left/a"])
        let drops = app.pane.drops
        let over = target(app.location("right"))
        // One drag, because what the folder allows is asked anew for each.
        let info = FakeDraggingInfo(board)
        try await app.wait {
            _ = drops.update(info, over: over)
            return app.model.fileCommands.hoverCapabilities[over.folder]??.symlinks == true
        }
        func answer(_ mask: NSDragOperation, _ flags: NSEvent.ModifierFlags = []) -> NSDragOperation {
            drops.modifierFlags = { flags }
            info.draggingSourceOperationMask = mask
            return drops.update(info, over: over)
        }
        #expect(answer([.copy, .move, .link, .generic]) == .move)
        #expect(answer(.copy) == .copy)
        // What the system leaves of the mask when ⌘ is down.
        #expect(answer(.generic, .command) == .generic)
        #expect(answer(.copy, .option) == .copy)
        #expect(answer([.copy, .link], [.control, .option]) == .link)
        #expect(answer(.copy, .command) == [])
        #expect(status(app) == DropFeedback.refused(.notAllowedBySource).text())
        #expect(answer(.link) == [])
        #expect(answer([]) == [])
    }

    @Test("The keys at the drop decide")
    func keys() async throws {
        let app = try await FileCommandApp(isOneVolume: true)
        defer { app.close() }
        let (a, right) = (app.location("left", "a"), app.location("right"))
        let info = app.beganDrag([a])
        #expect(app.pane.drops.update(info, over: target(right)) == .move)
        app.pane.drops.modifierFlags = { [.option, .capsLock] }
        #expect(try await drop(info, on: right, in: app) == [copyOf([a], to: right)])
    }

    @Test("A forced move that the mount points show to be between two volumes is not announced as a move")
    func forcedMoveBetweenVolumes() async throws {
        let app = try await FileCommandApp(isOneVolume: false)
        defer { app.close() }
        app.model.fileCommands.mountPoints = { [.root, path("right")] }
        let (a, right, drops) = (app.location("left", "a"), app.location("right"), app.pane.drops)
        let info = app.beganDrag([a])
        #expect(drops.update(info, over: target(right)) == .copy)
        #expect(status(app) == "Copy 1 item to “\u{2068}right\u{2069}”")
        drops.modifierFlags = { .command }
        #expect(drops.update(info, over: target(right)) == .move, "Taken, so that the alert can say why not")
        #expect(status(app) == "Items can’t be moved to another volume yet")
        #expect(try await drop(info, on: right, in: app).isEmpty)
        #expect(app.model.fileCommands.prompt?.kind == .moveNeedsOneVolume)
    }

    @Test("A folder that was read-only in one drag is asked again in the next one", arguments: [true, false])
    func asksAgain(isEndTold: Bool) async throws {
        let app = try await FileCommandApp(isOneVolume: true)
        defer { app.close() }
        func setReadOnly(_ readOnly: Bool) {
            app.model.fileCommands.fileSystem = {
                var capabilities = Capabilities.inMemoryDefault
                capabilities.readOnly = readOnly
                return InMemoryFileSystem(id: $0) { [capabilities] _ in capabilities }
            }
        }
        let (a, right, drops) = (app.location("left", "a"), app.location("right"), app.pane.drops)
        setReadOnly(true)
        let first = app.beganDrag([a])
        try await app.wait { drops.update(first, over: target(right)) == [] }
        #expect(status(app) == DropFeedback.refused(.readOnly).text())
        if isEndTold { drops.ended() }
        setReadOnly(false)
        #expect(drops.update(app.beganDrag([a]), over: target(right)) == .move)
    }

    // MARK: - Our own drags

    @Test("A drag of our own reads nothing from the pasteboard, in the other pane too")
    func ownDrag() async throws {
        let app = try await FileCommandApp(isOneVolume: true)
        defer { app.close() }
        let (a, b, right) = (app.location("left", "a"), app.location("left", "b"), app.location("right"))
        let board = TestPasteboard()
        board.writePromise()
        let info = app.beganDrag([a, b], on: board)
        #expect(app.content.paneArea.panes[1].drops.update(info, over: target(right)) == .move)
        #expect(try await drop(info, on: right, in: app) == [moveOf([a, b], to: right)])
        #expect(!board.isPromiseRead)
        _ = SystemPasteboard(board.board).sources()
        #expect(board.isPromiseRead, "It tells when it is read")
    }

    @Test("Only the same change of the pasteboard and a source of this process make a drag our own")
    func notOwn() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let drops = app.pane.drops
        let over = target(app.location("right"))
        let board = TestPasteboard()
        board.write(files: ["/left/b"])

        let other = FakeDraggingInfo(board, source: DragSourceDouble())
        drops.began(
            [app.location("left", "a")], sequenceNumber: other.draggingSequenceNumber,
            changeCount: board.board.changeCount - 1)
        _ = drops.update(other, over: over)
        #expect(other.pasteboardReads == 1)

        let foreign = FakeDraggingInfo(board)
        drops.began(
            [app.location("left", "a")], sequenceNumber: foreign.draggingSequenceNumber,
            changeCount: board.board.changeCount)
        _ = drops.update(foreign, over: over)
        #expect(foreign.pasteboardReads == 1)
    }

    @Test("The end of a session clears only its own drag")
    func sourceEnded() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let info = app.beganDrag([app.location("left", "a")])
        app.pane.drops.sourceEnded(sequenceNumber: info.draggingSequenceNumber - 1)
        #expect(app.model.pasteboard.ownDrag != nil)
        _ = app.pane.drops.update(info, over: target(app.location("right")))
        app.pane.drops.sourceEnded(sequenceNumber: info.draggingSequenceNumber)
        #expect(app.model.pasteboard.ownDrag == nil)
        #expect(app.pane.statusBar.drop == nil)
    }

    @Test("100,000 files of another app are read once for many updates")
    func manyForeign() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let board = TestPasteboard()
        // Takes seconds, in which the other tests need the main actor.
        await Task.detached { [name = board.board.name] in
            let items = (0..<100_000).map {
                let item = NSPasteboardItem()
                item.setString("file:///other/file%20\($0)", forType: .fileURL)
                return item
            }
            NSPasteboard(name: name).writeObjects(items)
        }.value
        let info = FakeDraggingInfo(board)
        for _ in 0..<50 {
            #expect(app.pane.drops.update(info, over: target(app.location("right"))) != [])
        }
        #expect(info.pasteboardReads == 1)
        #expect(app.pane.statusBar.drop == .accepted(.move, count: 100_000, folder: "right"))
    }

    @Test("A drag of our own with 100,000 items has its badge soon")
    func manyOwn() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let info = app.beganDrag((0..<100_000).map { app.location("other", "file \($0)") })
        let time = ContinuousClock().measure {
            #expect(app.pane.drops.update(info, over: target(app.location("right"))) == .move)
        }
        // Far more than it takes, because many tests can run at the same time.
        #expect(time < .seconds(10))
    }

    // MARK: - Feedback

    @Test("The status bar says what a drop would do, and then shows the summary again")
    func feedback() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let drops = app.pane.drops
        let summary = status(app)
        let (a, folder) = (app.location("left", "a"), app.location("left", "folder"))
        let info = app.beganDrag([a])
        #expect(drops.update(info, over: target(folder)) == .move)
        #expect(status(app) == "Move 1 item to “\u{2068}folder\u{2069}”")
        drops.modifierFlags = { .option }
        #expect(drops.update(info, over: target(folder)) == .copy)
        #expect(status(app) == "Copy 1 item to “\u{2068}folder\u{2069}”")
        // No target, as over results.
        #expect(drops.update(info, over: nil) == [])
        #expect(status(app) == summary)

        drops.modifierFlags = { [] }
        #expect(drops.update(info, over: target(app.location("left"))) == [])
        #expect(status(app) == "Already in this folder")
        #expect(!drops.perform(info, on: target(app.location("left"))))
        #expect(status(app) == summary)
        #expect(drops.update(app.beganDrag([folder]), over: target(folder)) == [])
        #expect(status(app) == "A folder cannot be put into itself")
        drops.ended()
        #expect(status(app) == summary)
        #expect(app.jobs.specs.isEmpty)
    }

    @Test("A folder on a server that is not connected refuses the drop")
    func notConnected() async throws {
        let app = try await FileCommandApp()
        defer { app.close() }
        let remote = Location(fileSystem: server, path: path("a"))
        #expect(app.pane.drops.update(app.beganDrag([app.location("left", "a")]), over: target(remote)) == [])
        #expect(app.pane.statusBar.drop == .refused(.notConnected))
    }

    @Test("The texts are whole sentences in the singular and the plural, and each refusal has its own")
    func texts() {
        func text(_ operation: FileOperation, _ count: Int, _ folder: String = "assets") -> String {
            DropFeedback.accepted(operation, count: count, folder: folder).text(locale: Locale(identifier: "en_GB"))
        }
        #expect(text(.copy, 1) == "Copy 1 item to “\u{2068}assets\u{2069}”")
        #expect(text(.copy, 3) == "Copy 3 items to “\u{2068}assets\u{2069}”")
        #expect(text(.move, 1) == "Move 1 item to “\u{2068}assets\u{2069}”")
        #expect(text(.move, 3) == "Move 3 items to “\u{2068}assets\u{2069}”")
        #expect(text(.link, 1) == "Make 1 link in “\u{2068}assets\u{2069}”")
        #expect(text(.link, 3) == "Make 3 links in “\u{2068}assets\u{2069}”")
        // What a server calls its folder neither breaks the sentence nor reorders it.
        #expect(text(.copy, 1, "a\u{202E}\nb") == "Copy 1 item to “\u{2068}a\\u{202E}\\u{0A}b\u{2069}”")
        let refusals: [DropRefusal] = [
            .readOnly, .notConnected, .alreadyThere, .intoItself, .notAllowedBySource, .notAvailable,
        ]
        #expect(Set(refusals.map { DropFeedback.refused($0).text() }).count == refusals.count)
    }

    // MARK: - The background

    /// In the middle of the file view.
    private func middle(of app: FileCommandApp) -> NSPoint {
        app.pane.container.convert(
            NSPoint(x: app.pane.container.bounds.midX, y: app.pane.container.bounds.midY), to: nil)
    }

    private func ring(_ app: FileCommandApp) -> DropRingView? {
        app.pane.container.subviews.last as? DropRingView
    }

    @Test(
        "The background of an empty folder takes a drop through its state view, with a ring around it",
        arguments: [ViewMode.list, .icons])
    func background(mode: ViewMode) async throws {
        let app = try await FileCommandApp([], mode: mode, chrome: StateChrome(), isOneVolume: true)
        defer { app.close() }
        try await app.wait { app.pane.stateViewController != nil }
        let view = try #require(app.dragDestination(at: middle(of: app)))
        #expect(view === app.pane.container)
        let (other, left) = (app.location("right", "other"), app.location("left"))

        let info = app.beganDrag([other])
        #expect(view.draggingEntered(info) == .move)
        #expect(ring(app)?.frame == view.bounds)
        view.draggingExited(info)
        #expect(ring(app) == nil && app.pane.statusBar.drop == nil)
        #expect(view.draggingUpdated(info) == .move)
        #expect(status(app) == "Move 1 item to “\u{2068}left\u{2069}”")
        #expect(view.performDragOperation(info))
        view.draggingEnded(info)
        #expect(ring(app) == nil && app.pane.statusBar.drop == nil)
        try await app.wait { !app.jobs.specs.isEmpty }
        #expect(app.jobs.specs == [moveOf([other], to: left)])

        // Refused: no ring.
        #expect(view.draggingEntered(app.beganDrag([app.location("left", "x")])) == [])
        #expect(ring(app) == nil)
    }

    @Test("Results take no drop on their background")
    func results() async throws {
        let app = try await FileCommandApp(search: ["left/a"])
        defer { app.close() }
        app.left.search(for: "a")
        try await app.wait { app.left.showsResults }
        let info = app.beganDrag([app.location("right", "other")])
        #expect(app.pane.container.draggingEntered(info) == [])
        #expect(!app.pane.container.performDragOperation(info))
        #expect(app.pane.statusBar.drop == nil)
    }

    @Test(
        "Every file view, the tabs and the path bar get the controller of their pane",
        arguments: fileViewModes + [.icons])
    func handedOn(_ mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode)
        defer { app.close() }
        for pane in app.content.paneArea.panes {
            #expect(app.fileView(of: pane).drops === pane.drops)
            #expect(pane.tabStrip.drops === pane.drops && pane.pathBar.drops === pane.drops)
        }
        #expect(app.pane.drops !== app.content.paneArea.panes[1].drops)
    }

    // MARK: - Spring-loading

    private struct Sprung {
        let app: FileCommandApp
        let info: FakeDraggingInfo
        let folder: DropTarget
    }

    /// A drag of /right/other that has opened /left/folder in the first pane.
    private func sprung() async throws -> Sprung {
        let clock = ManualClock()
        let app = try await FileCommandApp(springClock: clock, isOneVolume: true)
        let place = app.location("left", "folder")
        let folder = target(place) { [model = app.model, left = app.left] in
            model.springLoading.navigate(left, to: place)
        }
        let info = app.beganDrag([app.location("right", "other")])
        #expect(app.pane.drops.update(info, over: folder) == .move)
        await clock.waitForSleeper()
        clock.advance(by: SpringLoading.delay)
        try await app.wait { app.left.location == place }
        return Sprung(app: app, info: info, folder: folder)
    }

    @Test("After a drop the pane goes back, and the job goes to the folder that was under the pointer")
    func springDrop() async throws {
        let sprung = try await sprung()
        let (app, view) = (sprung.app, sprung.app.pane.container)
        defer { app.close() }
        // Now over the background of the folder that has opened.
        #expect(view.draggingUpdated(sprung.info) == .move)
        #expect(view.performDragOperation(sprung.info))
        #expect(app.left.location == app.location("left"))
        try await app.wait { !app.jobs.specs.isEmpty }
        #expect(app.jobs.specs == [moveOf([app.location("right", "other")], to: sprung.folder.folder)])
    }

    @Test("After a cancel the pane goes back", arguments: [true, false])
    func springCancel(byEvent: Bool) async throws {
        let sprung = try await sprung()
        let app = sprung.app
        defer { app.close() }
        app.pane.drops.exited()
        #expect(app.left.location == sprung.folder.folder)
        if byEvent {
            let event = mouse(.mouseMoved, at: .zero, in: app.window)
            NSApplication.shared.sendEvent(event)
            #expect(app.left.location == sprung.folder.folder)
            app.pane.drops.endWatch.pressedMouseButtons = { 0 }
            NSApplication.shared.sendEvent(event)
        } else {
            app.pane.drops.sourceEnded(sequenceNumber: sprung.info.draggingSequenceNumber)
        }
        #expect(app.left.location == app.location("left"))
        #expect(app.jobs.specs.isEmpty)

        // Nobody listens any more.
        let place = sprung.folder.folder
        app.left.navigate(to: place)
        app.pane.drops.endWatch.pressedMouseButtons = {
            Issue.record("Still watching")
            return 0
        }
        NSApplication.shared.sendEvent(mouse(.mouseMoved, at: .zero, in: app.window))
        #expect(app.left.location == place)
    }

    @Test("A dragged folder does not open under its own drag, and a refused one that is not dragged does")
    func whatOpens() async throws {
        let clock = ManualClock()
        let app = try await FileCommandApp(springClock: clock)
        defer { app.close() }
        let (left, folder) = (app.location("left"), app.location("left", "folder"))
        let info = app.beganDrag([folder])
        #expect(app.pane.drops.update(info, over: target(folder) {}) == [])
        try await app.settle()
        #expect(clock.sleeperCount == 0)
        #expect(app.pane.drops.update(info, over: target(left) {}) == [])
        await clock.waitForSleeper()
        app.pane.drops.exited()
        try await app.wait { clock.sleeperCount == 0 }
    }

    // MARK: - Commands

    @Test("The context menu and the menu bar look at the pasteboard first")
    func refresh() async throws {
        let board = TestPasteboard()
        let app = try await FileCommandApp(pasteboard: SystemPasteboard(board.board))
        defer { app.close() }
        func canPasteInMenu() -> Bool? {
            app.fileView.emptySpaceMenu()?.items.first { $0.title == Command.paste.id }?.isEnabled
        }
        #expect(canPasteInMenu() == false)
        board.write(files: ["/right/other"])
        #expect(canPasteInMenu() == true)
        #expect(app.fileView.content.actions.isCommandEnabled?(.paste) == true)
        SystemPasteboard(board.board).write(text: "x")
        #expect(app.fileView.content.actions.isCommandEnabled?(.paste) == false)
    }
}
