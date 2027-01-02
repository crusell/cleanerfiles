import AppCore
import AppKit
import ConnectionStore
import EngineProtocol
import Foundation
import InMemoryFS
import LocalFS
import PaneUI
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// Gives every job that is submitted an identifier, and keeps what was asked for.
private final class SubmitEngine: Sendable {
    private let state = Mutex<[JobSpec]>([])

    var specs: [JobSpec] { state.withLock { $0 } }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                switch request {
                case .submit(let spec):
                    state.withLock { $0.append(spec) }
                    return .jobID(JobID())
                case .listJobs: return .jobs([])
                default: return .done
                }
            }, status: { .idle }, renewSession: {}, allowRelaunch: {})
    }
}

/// A pasteboard of no system, for the drags and for the commands of a window.
@MainActor final class FakeFilePasteboard: FilePasteboard {
    var changeCount = 7
    var held: [DropSource] = []
    private(set) var reads = 0

    var hasFiles: Bool { !held.isEmpty }

    func sources() -> [DropSource] {
        reads += 1
        return held
    }

    func write(_ items: [DraggedLocation]) -> Int {
        held = items.map { .location($0.location) }
        changeCount += 1
        return changeCount
    }

    func write(text: String) {
        held = []
        changeCount += 1
    }
}

/// A window whose favourite is the real folder `favourite` of a temporary folder.
@MainActor private final class Fixture {
    let root: URL
    let home: VFSPath
    let engine = SubmitEngine()
    let pasteboard = FakeFilePasteboard()
    let clock = ManualClock()
    let window: MainWindow
    let drops: SidebarDrops

    var model: WindowModel { window.model }
    var commands: FileCommandsModel { model.fileCommands }
    var specs: [JobSpec] { engine.specs }

    /// `isOneVolume` is what a comparison of the volumes finds.
    init(isOneVolume: Bool = true, files: (any FileSystem)? = nil) async throws {
        let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporary) }
        root = URL(filePath: String(cString: temporary)).appending(path: "cfm-drops-\(UUID().uuidString)")
        home = try DiskFileSystem.path(root.path)
        for folder in ["store", "favourite", "items"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appending(path: "items/a"))

        let fileSystem: any FileSystem = files ?? InMemoryFileSystem(id: .local)
        let store = root.appending(path: "store")
        let services = FolderServices(
            fileSystem: { _ in fileSystem },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: home,
            // Without the default favourites, which would be folders of the user.
            library: { _ in try ConnectionLibrary(directory: store, defaultFavourites: []) })
        let transfers = TransferQueueModel(engine: engine.engine)
        let tab = { [home] in PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: home))) }
        let model = WindowModel(
            first: tab(), second: tab(), homeFolder: home, transfers: transfers,
            pasteboard: PasteboardModel(pasteboard), springLoading: SpringLoading(clock: clock))
        window = MainWindow(
            model: model, services: services, sidebar: SidebarModel(services: services),
            eject: EjectModel(transfers: transfers, leave: { _ in }, eject: services.eject), store: nil,
            prompts: nil, conflicts: nil, coordinator: nil, remote: nil
        ) { _ in }
        let usb = try VFSPath(components: [FileName(raw: Data("usb".utf8))])
        model.fileCommands.mountPoints = { [.root, usb] }
        model.fileCommands.isOneVolume = { _, _ in isOneVolume }
        drops = SidebarDrops { [pasteboard] in pasteboard }
        drops.modifierFlags = { [] }
        drops.endWatch.pressedMouseButtons = { 1 }
        // The library has been read once a favourite can be added.
        try await wait { window.sidebar.canAddFavourite(location("favourite")) }
        await window.sidebar.addFavourite(location("favourite"))
        try await wait { !favourites.isEmpty }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var favourites: [SidebarItem] { window.sidebar.sections.first { $0.kind == .favourites }?.items ?? [] }
    var favourite: SidebarItem { favourites[0] }

    func location(_ names: String...) -> Location {
        let names = names.map { FileName(raw: Data($0.utf8)) }
        return Location(fileSystem: .local, path: try! VFSPath(components: home.components + names))
    }

    var item: Location { location("items", "a") }

    /// An item of another app, or of ours without the hand-over.
    func foreign() { pasteboard.held = [.location(item)] }

    func own(changeCount: Int? = nil) {
        model.pasteboard.ownDrag = OwnDrag(
            sequenceNumber: 1, changeCount: changeCount ?? pasteboard.changeCount, sources: [.location(item)])
    }

    func update(_ session: Int = 1, mask: Set<FileOperation> = [.copy, .move, .link]) -> FileOperation? {
        drops.update(session: session, over: favourite, mask: mask, in: window)
    }

    /// Returns when the job has been submitted, or refused with an alert.
    func drop(_ session: Int = 1, mask: Set<FileOperation> = [.copy, .move, .link]) async throws {
        let task = try #require(drops.perform(session: session, on: favourite, mask: mask, in: window))
        await task.value
    }

    func wait(
        at location: SourceLocation = #_sourceLocation, until condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        var turns = 0
        while !condition() {
            turns += 1
            try #require(
                turns < 50 || ContinuousClock.now < deadline, "The condition was not met in time",
                sourceLocation: location)
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func job(_ operation: JobSpec.Operation) -> JobSpec {
        JobSpec(operation: operation, conflictPolicy: .ask, origin: .dragAndDrop)
    }

    func move(to folder: Location) -> JobSpec {
        job(.move(sources: [SourceRef(location: item)], destinationDirectory: folder))
    }

    func copy(to folder: Location) -> JobSpec {
        job(.copy(sources: [SourceRef(location: item)], destinationDirectory: folder))
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SidebarDrops {
    @Test("A drop on a favourite gives one job into its folder")
    func drop() async throws {
        let fixture = try await Fixture()
        fixture.own()
        #expect(fixture.update() == .move)
        #expect(fixture.drops.target == fixture.favourite.id)
        try await fixture.drop()
        #expect(fixture.specs == [fixture.move(to: fixture.location("favourite"))])
        #expect(fixture.drops.target == nil)
        #expect(fixture.pasteboard.reads == 0, "Our own drag is handed over")
        #expect(fixture.drops.perform(session: 1, on: fixture.favourite, mask: [.move], in: fixture.window) == nil)
        #expect(fixture.specs.count == 1, "A drag is dropped once")
    }

    @Test("SwiftUI can hand over the drop after the end of the drag")
    func dropAfterEnd() async throws {
        let fixture = try await Fixture()
        fixture.own()
        #expect(fixture.update() == .move)
        fixture.drops.ended(in: fixture.window)
        try await fixture.drop()
        #expect(fixture.specs == [fixture.move(to: fixture.location("favourite"))])
    }

    @Test("A favourite whose folder was renamed gets the job at its new place")
    func renamed() async throws {
        let fixture = try await Fixture()
        try FileManager.default.moveItem(
            at: fixture.root.appending(path: "favourite"), to: fixture.root.appending(path: "renamed"))
        fixture.own()
        #expect(fixture.update() == .move)
        try await fixture.drop()
        #expect(fixture.specs == [fixture.move(to: fixture.location("renamed"))])
    }

    @Test("A favourite whose folder is gone by the drop says so and submits nothing")
    func gone() async throws {
        let fixture = try await Fixture(files: LocalFS())
        try FileManager.default.removeItem(at: fixture.root.appending(path: "favourite"))
        fixture.own()
        #expect(fixture.update() == .move)
        try await fixture.drop()
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt != nil)
        #expect(fixture.favourite.isMissing)
    }

    @Test("A missing favourite refuses")
    func missing() async throws {
        let fixture = try await Fixture()
        try FileManager.default.removeItem(at: fixture.root.appending(path: "favourite"))
        #expect(await fixture.window.favouriteFolder(fixture.favourite.id) == nil)
        fixture.own()
        #expect(fixture.update() == nil)
        #expect(fixture.drops.target == nil)
        #expect(fixture.drops.perform(session: 1, on: fixture.favourite, mask: [.move], in: fixture.window) == nil)
        #expect(fixture.specs.isEmpty)
    }

    @Test("Option copies on one volume")
    func option() async throws {
        let fixture = try await Fixture()
        fixture.drops.modifierFlags = { .option }
        fixture.own()
        #expect(fixture.update() == .copy)
        try await fixture.drop()
        #expect(fixture.specs == [fixture.copy(to: fixture.location("favourite"))])
    }

    @Test("Command across volumes submits nothing and says why")
    func command() async throws {
        let fixture = try await Fixture(isOneVolume: false)
        fixture.drops.modifierFlags = { .command }
        fixture.own()
        // The badge goes by the mount points, which have both on one volume.
        #expect(fixture.update() == .move)
        try await fixture.drop()
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .moveNeedsOneVolume)
    }

    @Test("A drag of another app that allows only a copy copies on one volume, and refuses Command")
    func foreignMask() async throws {
        let fixture = try await Fixture()
        fixture.foreign()
        #expect(fixture.update(mask: [.copy]) == .copy)
        try await fixture.drop(mask: [.copy])
        #expect(fixture.specs == [fixture.copy(to: fixture.location("favourite"))])

        fixture.drops.modifierFlags = { .command }
        #expect(fixture.update(2, mask: [.copy]) == nil)
        #expect(fixture.drops.perform(session: 2, on: fixture.favourite, mask: [.copy], in: fixture.window) == nil)
        #expect(fixture.specs.count == 1)
    }

    @Test("Our own drag ignores the mask")
    func ownMask() async throws {
        let fixture = try await Fixture()
        fixture.own()
        #expect(fixture.update(mask: [.copy]) == .move)
        try await fixture.drop(mask: [.copy])
        #expect(fixture.specs == [fixture.move(to: fixture.location("favourite"))])
    }

    @Test("An own drag of another change of the pasteboard is not used, and the pasteboard is read once")
    func staleOwnDrag() async throws {
        let fixture = try await Fixture()
        fixture.own(changeCount: fixture.pasteboard.changeCount - 1)
        let other = fixture.location("items", "b")
        fixture.pasteboard.held = [.location(other)]
        #expect(fixture.update(mask: [.copy]) == .copy)
        #expect(fixture.update(mask: [.copy]) == .copy)
        try await fixture.drop(mask: [.copy])
        #expect(
            fixture.specs == [
                fixture.job(
                    .copy(sources: [SourceRef(location: other)], destinationDirectory: fixture.location("favourite")))
            ])
        #expect(fixture.pasteboard.reads == 1)
    }

    @Test("Text and promised files are refused")
    func noFiles() async throws {
        let fixture = try await Fixture()
        let system = NSPasteboard.withUniqueName()
        defer { system.releaseGlobally() }
        let types =
            [NSPasteboard.PasteboardType.string]
            + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        system.declareTypes(types, owner: nil)
        system.setString("file", forType: .string)
        let drops = SidebarDrops { SystemPasteboard(system) }
        drops.modifierFlags = { [] }
        #expect(drops.update(session: 1, over: fixture.favourite, mask: [.copy], in: fixture.window) == nil)
        #expect(drops.perform(session: 1, on: fixture.favourite, mask: [.copy], in: fixture.window) == nil)
        #expect(fixture.specs.isEmpty)
    }

    @Test("A favourite springs open in the active pane, which goes back when the drag ends")
    func spring() async throws {
        let fixture = try await Fixture()
        let tab = fixture.model.pane(fixture.model.activePane).currentTab
        fixture.own()
        _ = fixture.update()
        await fixture.clock.waitForSleepers(1)
        fixture.clock.advance(by: SpringLoading.delay)
        try await fixture.wait { tab.location == fixture.location("favourite") }
        fixture.drops.ended(in: fixture.window)
        #expect(tab.location == Location(fileSystem: .local, path: fixture.home))
    }

    @Test("A drag that has left a favourite opens nothing")
    func left() async throws {
        let fixture = try await Fixture()
        fixture.own()
        _ = fixture.update()
        await fixture.clock.waitForSleepers(1)
        fixture.drops.leave(fixture.favourite.id, in: fixture.window)
        #expect(fixture.drops.target == nil)
        try await fixture.wait { fixture.clock.sleeperCount == 0 }
    }

    @Test("A folder dropped between favourites is added once, and a file is not")
    func add() async throws {
        let fixture = try await Fixture()
        let folder = fixture.root.appending(path: "items", directoryHint: .isDirectory)
        let file = fixture.root.appending(path: "items/a")
        await fixture.drops.add([folder, file, folder], to: fixture.window.sidebar).value
        try await fixture.wait { fixture.favourites.count == 2 }
        await fixture.drops.add([folder], to: fixture.window.sidebar).value
        #expect(fixture.favourites.map(\.location) == [fixture.location("favourite"), fixture.location("items")])
    }
}
