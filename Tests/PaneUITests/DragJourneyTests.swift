import AppKit
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

private let modes = fileViewModes + [.icons]

/// An opaque state view over an empty folder.
private final class CoveringChrome: PaneChromeProvider {
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        let controller = NSViewController()
        controller.view = NSView()
        return controller
    }
}

private func job(_ operation: JobSpec.Operation, _ origin: JobSpec.Origin = .dragAndDrop) -> JobSpec {
    JobSpec(operation: operation, conflictPolicy: .ask, origin: origin)
}

private func move(_ items: [Location], to folder: Location, _ origin: JobSpec.Origin = .dragAndDrop) -> JobSpec {
    job(.move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder), origin)
}

private func copy(_ items: [Location], to folder: Location, _ origin: JobSpec.Origin = .dragAndDrop) -> JobSpec {
    job(.copy(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder), origin)
}

extension FileCommandApp {
    /// A drag of these items that a view of this window has begun.
    fileprivate func startDrag(_ items: [Location]) -> FakeDraggingInfo {
        // The mask that the system makes of the keys is not to be looked at.
        let info = FakeDraggingInfo(source: DragSourceDouble(), mask: [])
        pane.drops.began(items, sequenceNumber: info.draggingSequenceNumber, changeCount: 1)
        return info
    }

    /// Moves the drag to this point of the window and returns the view that AppKit would tell, with its answer.
    fileprivate func move(_ info: FakeDraggingInfo, to point: NSPoint) throws -> (view: NSView, NSDragOperation) {
        info.draggingLocation = point
        info.draggingDestinationWindow = window
        let view = try #require(dragDestination(at: point))
        _ = view.draggingEntered(info)
        return (view, view.draggingUpdated(info))
    }

    fileprivate func point(on text: String, of pane: PaneViewController) throws -> NSPoint {
        let view = fileView(of: pane)
        let row = try #require(view.dataSource.row(of: name(text)))
        let frame = view.content.frame(ofRow: row)
        return view.content.convert(NSPoint(x: frame.minX + min(60, frame.width / 2), y: frame.midY), to: nil)
    }

    /// Near the bottom of the pane's file view, where no row is; in column view of the active column.
    fileprivate func emptyPoint(of pane: PaneViewController) -> NSPoint {
        let clip = fileView(of: pane).scrollView.contentView
        return clip.convert(NSPoint(x: clip.bounds.midX, y: clip.bounds.maxY - 20), to: nil)
    }
}

/// For what is not shown in a window, and so has no `FileCommandApp.wait`.
@MainActor private func until(
    _ condition: () -> Bool, at location: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    var turns = 0
    while !condition() {
        turns += 1
        try #require(turns < 50 || ContinuousClock.now < deadline, "Not met in time", sourceLocation: location)
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Whole ways through the app: from one view, pane or window to another, down to the job that the engine gets.
@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(4)))
struct Unit_App_DragJourney {
    @Test("A drag from the left pane to a folder row of the right one moves into it", arguments: modes)
    func toFolderRow(mode: ViewMode) async throws {
        let app = try await FileCommandApp(mode: mode, isOneVolume: true)
        defer { app.close() }
        let right = app.content.paneArea.panes[1]
        let second = app.model.panes.second.currentTab
        second.viewMode = mode
        try await app.files.createDirectory(path("right", "inbox"))
        second.listing.reload()
        try await app.wait { app.shownNames(right).contains("inbox") }
        try await app.settle()

        let info = app.startDrag([app.location("left", "a")])
        let (view, operation) = try app.move(info, to: app.point(on: "inbox", of: right))
        #expect(operation == .move)
        #expect(view.performDragOperation(info))
        view.draggingEnded(info)
        try await app.wait { !app.jobs.specs.isEmpty }
        try await app.settle()
        #expect(app.jobs.specs == [move([app.location("left", "a")], to: app.location("right", "inbox"))])
    }

    @Test("A drop on an empty pane goes into its folder", arguments: modes, [false, true])
    func emptyPane(mode: ViewMode, isCovered: Bool) async throws {
        let chrome: any PaneChromeProvider = isCovered ? CoveringChrome() : NoChrome()
        let app = try await FileCommandApp([], mode: mode, chrome: chrome, isOneVolume: true)
        defer { app.close() }
        try await app.settle()

        let info = app.startDrag([app.location("right", "other")])
        let (view, operation) = try app.move(info, to: app.emptyPoint(of: app.pane))
        #expect(operation == .move)
        #expect(view.performDragOperation(info))
        view.draggingEnded(info)
        try await app.wait { !app.jobs.specs.isEmpty }
        try await app.settle()
        #expect(app.jobs.specs == [move([app.location("right", "other")], to: app.location("left"))])
    }

    @Test("A folder that is hovered opens, takes the drop, and the pane goes back", arguments: modes)
    func hoverDropBack(mode: ViewMode) async throws {
        let clock = ManualClock()
        let app = try await FileCommandApp(mode: mode, springClock: clock, isOneVolume: true)
        defer { app.close() }
        try await app.settle()
        let folder = app.location("left", "folder")

        let info = app.startDrag([app.location("right", "other")])
        #expect(try app.move(info, to: app.point(on: "folder", of: app.pane)).1 == .move)
        await clock.waitForSleeper()
        clock.advance(by: SpringLoading.delay)
        try await app.wait { app.left.location == folder }
        try await app.settle()

        let (view, operation) = try app.move(info, to: app.emptyPoint(of: app.pane))
        #expect(operation == .move)
        #expect(view.performDragOperation(info))
        view.draggingEnded(info)
        #expect(app.left.location == app.location("left"))
        try await app.wait { !app.jobs.specs.isEmpty }
        try await app.settle()
        #expect(app.jobs.specs == [move([app.location("right", "other")], to: folder)])
    }

    @Test("What one window copies, another window of the same app pastes")
    func pasteInOtherWindow() async throws {
        let jobs = CommandEngine()
        let files = InMemoryFileSystem(id: .local)
        for folder in ["left", "right"] { try await files.createDirectory(path(folder)) }
        try await files.writeFile(path("left", "a"), Data())
        let board = TestPasteboard()
        let windows = MainWindows(
            arguments: [], services: quietServices(files), transfers: TransferQueueModel(engine: jobs.engine),
            pasteboard: PasteboardModel(SystemPasteboard(board.board))
        ) { _ in }
        let (first, second) = (windows.window(WindowID()), windows.window(WindowID()))
        #expect(first !== second)
        let (left, right) = (
            Location(fileSystem: .local, path: path("left")), Location(fileSystem: .local, path: path("right"))
        )
        first.model.panes.first.currentTab.navigate(to: left)
        second.model.panes.first.currentTab.navigate(to: right)
        first.model.panes.first.currentTab.selection = Selection(names: [name("a")])
        try await until { first.model.panes.first.currentTab.selectedEntries.count == 1 }

        #expect(second.model.state(of: .paste) == .disabled(.nothingToPaste))
        first.model.perform(.copy)
        #expect(second.model.state(of: .paste) == .enabled)
        second.model.perform(.paste)
        try await until { !jobs.specs.isEmpty }
        #expect(jobs.specs == [copy([Location(fileSystem: .local, path: path("left", "a"))], to: right, .user)])
    }

    @Test("A cut moves when it is pasted, and a second paste of it copies")
    func cutPastePaste() async throws {
        let board = TestPasteboard()
        let app = try await FileCommandApp(pasteboard: SystemPasteboard(board.board), isOneVolume: true)
        defer { app.close() }
        let (a, right) = (app.location("left", "a"), app.location("right"))
        await app.select("a")
        app.model.perform(.cut)
        #expect(app.model.pasteboard.cut == [a])
        app.model.activePane = .second
        app.model.perform(.paste)
        #expect(app.model.pasteboard.cut.isEmpty)
        try await app.wait { app.jobs.specs.count == 1 }
        app.model.perform(.paste)
        try await app.wait { app.jobs.specs.count == 2 }
        #expect(app.jobs.specs == [move([a], to: right, .user), copy([a], to: right, .user)])
    }

    @Test("A forced move to another volume is refused in the window of the target")
    func commandDropAcrossVolumes() async throws {
        let shared = PasteboardModel()
        let source = try await FileCommandApp(sharing: shared)
        defer { source.close() }
        let target = try await FileCommandApp(isOneVolume: false, sharing: shared)
        defer { target.close() }
        let right = target.content.paneArea.panes[1]
        right.drops.modifierFlags = { [.command] }

        let info = source.startDrag([source.location("left", "a")])
        let (view, operation) = try target.move(info, to: target.emptyPoint(of: right))
        // The badge goes by the mount points, and knows of one volume only.
        #expect(operation != [])
        #expect(view.performDragOperation(info))
        view.draggingEnded(info)
        source.pane.drops.sourceEnded(sequenceNumber: info.draggingSequenceNumber)
        try await target.wait { target.model.fileCommands.prompt != nil }
        try await target.settle()
        #expect(target.model.fileCommands.prompt?.kind == .moveNeedsOneVolume)
        #expect(source.model.fileCommands.prompt == nil)
        #expect(source.jobs.specs.isEmpty && target.jobs.specs.isEmpty)
        #expect(info.pasteboardReads == 0)
    }

    @Test(
        "Promised files are kept when nobody knows whether the engine has taken their job",
        arguments: [VFSError.connectionLost, .cancelled, .timedOut, .readOnly])
    func unknownOutcome(error: VFSError) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "journey-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = DropStaging(directory: root.appending(path: "Drops"))
        let app = try await FileCommandApp(staging: staging)
        defer { app.close() }
        app.jobs.failSubmits(with: error)
        let folder = try await staging.makeFolder()
        let file = folder.url.appending(path: "mail.eml")
        try Data("x".utf8).write(to: file)

        await app.model.fileCommands.dropPromised([file], failed: 0, in: folder, to: app.location("right")).value

        #expect(app.jobs.specs.count == 1)
        // A plain refusal of the engine says that there is no job.
        let isKept = error != .readOnly
        #expect(FileManager.default.fileExists(atPath: file.path) == isKept)
        #expect(FileManager.default.fileExists(atPath: folder.url.path + ".job") == isKept)
    }
}
