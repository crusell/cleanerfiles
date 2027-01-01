import AppKit
import Credentials
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// An engine that takes every job, which then runs until the test ends it. It changes no file.
final class CommandEngine: Sendable {
    private struct State {
        var specs: [JobSpec] = []
        var jobs: [JobID: Job] = [:]
        var items: [JobID: [JobItem]] = [:]
        var revision: UInt64 = 0
        var submitError: VFSError?
    }

    private let state = Mutex(State())
    let updates = AsyncStream.makeStream(of: EngineUpdate.self)

    /// In the order in which they were submitted.
    var specs: [JobSpec] { state.withLock { $0.specs } }
    /// The jobs that run, in the same order.
    var jobIDs: [JobID] { state.withLock { state in state.jobs.values.filter { !$0.state.isTerminal }.map(\.id) } }

    /// From now on every submit throws this. The job is recorded all the same, as the engine can have taken it.
    func failSubmits(with error: VFSError) {
        state.withLock { $0.submitError = error }
    }

    func answer(_ job: JobID, with items: [JobItem]) {
        state.withLock { $0.items[job] = items }
    }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                try state.withLock { state in
                    switch request {
                    case .listJobs:
                        return .jobs(Array(state.jobs.values))
                    case .jobItems(let job, let page):
                        return .jobItems(JobItemPage(items: page == 0 ? state.items[job] ?? [] : [], hasMore: false))
                    case .submit(let spec):
                        state.specs.append(spec)
                        if let error = state.submitError { throw error }
                        let id = JobID()
                        state.jobs[id] = Self.job(id, spec, .running, revision: 0)
                        return .jobID(id)
                    default:
                        return .done
                    }
                }
            }, status: { .idle }, renewSession: {}, allowRelaunch: {})
    }

    private static func job(_ id: JobID, _ spec: JobSpec, _ state: JobState, revision: UInt64) -> Job {
        Job(
            id: id, spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: state, pauseReason: nil,
            counters: TransferFixtures.counters(), createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
            finishedAt: state.isTerminal ? Date(timeIntervalSince1970: 1) : nil, summary: nil, revision: revision)
    }

    /// The end of a job, with the folders that it has changed.
    func finish(_ id: JobID, _ end: JobState = .completed, in folders: [Location]) {
        let revision = self.state.withLock { state in
            state.revision += 1
            state.jobs[id] = state.jobs[id].map { Self.job(id, $0.spec, end, revision: state.revision) }
            return state.revision
        }
        updates.continuation.yield(
            .event(
                .jobStateChanged(
                    JobStateChange(
                        jobID: id, state: end, pauseReason: nil, counters: TransferFixtures.counters(),
                        changedDirectories: folders, summary: nil, revision: revision))))
    }
}

/// A window with /left and /right, built as `MainWindows` builds it, over files in memory, whose watchers report nothing, with
/// the engine of the app without a process. It is shown in a window that is not on any screen.
@MainActor
final class FileCommandApp {
    /// `AppEngine` is made before the window, which needs its queue.
    @MainActor private final class Holder {
        var main: MainWindow?

        var tabs: [TabModel] { main.map { $0.model.panes.first.tabs + $0.model.panes.second.tabs } ?? [] }
    }

    let jobs = CommandEngine()
    let files: InMemoryFileSystem
    let appEngine: AppEngine
    let main: MainWindow
    let content: ContentSplitViewController
    let window: OffscreenWindow
    private let holder = Holder()

    var model: WindowModel { main.model }
    var left: TabModel { model.panes.first.currentTab }
    var pane: PaneViewController { content.paneArea.panes[0] }

    /// The file view of the pane; in column view its active column.
    var fileView: FileViewController { fileView(of: pane) }

    func fileView(of pane: PaneViewController) -> FileViewController {
        if let columns = pane.fileViewController as? ColumnViewController { return columns.activeColumn.list }
        return pane.fileViewController as! FileViewController
    }

    /// `names` are in /left, those that end with a slash are folders. /right has "other". `springClock` times
    /// spring-loading, and `isOneVolume` is what a comparison of the volumes of a drop or a move finds. Two apps that
    /// share a pasteboard model are to each other as two windows of one app.
    init(
        _ names: [String] = ["a", "b", "folder/"], mode: ViewMode = .list, parentRow: Bool = false,
        search: [String] = [], chrome: any PaneChromeProvider = NoChrome(), pasteboard: (any FilePasteboard)? = nil,
        staging: DropStaging? = nil, springClock: any Clock<Duration> = ContinuousClock(), isOneVolume: Bool? = nil,
        sharing shared: PasteboardModel? = nil
    ) async throws {
        files = InMemoryFileSystem(id: .local)
        for folder in ["left", "right"] { try await files.createDirectory(path(folder)) }
        try await files.writeFile(path("right", "other"), Data())
        for name in names {
            if name.hasSuffix("/") {
                try await files.createDirectory(path("left", String(name.dropLast())))
            } else {
                try await files.writeFile(path("left", name), Data())
            }
        }
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: ConnectionStates(),
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        appEngine = AppEngine(
            jobs: jobs.engine, updates: jobs.updates.stream, coordinator: coordinator,
            listings: { [holder] in
                holder.tabs.flatMap { tab in tab.listings.map { (tab.location.fileSystem, $0) } }
            },
            directoriesChanged: { [holder] in
                holder.main?.folders.first.directoriesChanged(Set($0))
                holder.main?.folders.second.directoriesChanged(Set($0))
            })
        var services = quietServices(files)
        services.search = { _ in
            AsyncStream { events in
                if let event = try? found(search) { events.yield(event) }
                events.finish()
            }
        }
        func paneModel(_ folder: String) -> PaneModel {
            PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: path(folder))))
        }
        // `MainWindows` has no way to hand over a clock.
        let model = WindowModel(
            first: paneModel("left"), second: paneModel("right"), homeFolder: services.homeFolder,
            transfers: appEngine.transfers, pasteboard: shared ?? PasteboardModel(pasteboard), staging: staging,
            springLoading: SpringLoading(clock: springClock))
        main = MainWindow(
            model: model, services: services, sidebar: SidebarModel(services: services),
            eject: EjectModel(transfers: appEngine.transfers, leave: { _ in }, eject: services.eject), store: nil,
            prompts: appEngine.prompts, conflicts: appEngine.conflicts, coordinator: nil
        ) { _ in }
        holder.main = main
        if let isOneVolume { model.fileCommands.isOneVolume = { _, _ in isOneVolume } }
        main.model.settings.showsParentFolderRow = parentRow
        main.model.panes.first.currentTab.viewMode = mode
        content = ContentSplitViewController(window: main, chrome: chrome)
        window = OffscreenWindow(showing: content, size: NSSize(width: 1_200, height: 500))
        for pane in content.paneArea.panes {
            // Nobody holds a key down, and the button is down for as long as the test does not say that it is not.
            pane.drops.modifierFlags = { [] }
            pane.drops.pressedMouseButtons = { 1 }
        }
        appEngine.start()
        try await wait {
            shownNames(pane).count == names.count && left.capabilities != nil
        }
        window.makeFirstResponder(fileView.content)
        await updated()
    }

    func close() { window.close() }

    func location(_ components: String...) -> Location {
        Location(fileSystem: .local, path: try! VFSPath(components: components.map(name)))
    }

    func wait(
        at location: SourceLocation = #_sourceLocation, until condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        // A turn on the main thread can take over a second when all tests run, so the condition also gets this many.
        var turns = 0
        while !condition() {
            turns += 1
            try #require(
                turns < 50 || ContinuousClock.now < deadline, "The condition was not met in time",
                sourceLocation: location)
            try await Task.sleep(for: .milliseconds(1))
            window.update()
        }
    }

    /// Time for what is under way to arrive, before a test says that nothing came.
    func settle() async throws {
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(5))
            await updated()
            window.update()
        }
    }

    func shownNames(_ pane: PaneViewController) -> [String] {
        guard pane.fileViewController != nil else { return [] }
        return fileView(of: pane).dataSource.names.map(\.display)
    }

    func row(of text: String) -> Int? { fileView.dataSource.row(of: name(text)) }

    func select(_ names: String...) async {
        left.selection = Selection(names: Set(names.map(name)))
        await updated()
    }

    /// Puts a file into /left, or takes one out, as another program would, and has the pane read it.
    func changeFiles(_ change: () async throws -> Void) async throws {
        try await change()
        left.listing.reload()
    }

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        window.sendEvent(key.event(flags, in: window))
    }

    var editors: [RenameEditorView] {
        func find(_ view: NSView) -> [RenameEditorView] {
            ((view as? RenameEditorView).map { [$0] } ?? []) + view.subviews.flatMap(find)
        }
        return window.contentView.map(find) ?? []
    }
}
