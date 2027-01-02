import ConnectionStore
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The windows as the app builds them, with a library in a temporary folder. One engine has the connections and the
/// comparisons, and the test writes its answers.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_SyncCommands {
    private let base = CoordinatorFixture()
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
        "cfm-sync-\(UUID().uuidString)")
    private let library: ConnectionLibrary
    private let windows: MainWindows
    private let remote: RemoteConnections
    private let sessions: SyncSessions
    private let pin = Data(repeating: 7, count: 32)
    private var opened: [SyncSessionID] = []

    private var engine: JobEngineDouble { base.engine }
    private var connects: Int { engine.requests.count { if case .connect = $0 { true } else { false } } }

    init() throws {
        library = try ConnectionLibrary(directory: folder)
        let files = InMemoryFileSystem(id: .local)
        let services = testServices(files, library: { [library] _ in library })
            .reaching { InMemoryFileSystem(id: .connection($0)) }
        windows = MainWindows(
            arguments: [], services: services, transfers: TransferQueueModel(engine: base.engine.engine),
            prompts: base.queue, coordinator: base.coordinator
        ) { _ in }
        sessions = try #require(windows.sync)
        remote = try #require(sessions.remote)
        windows.onOpenSync = { [weak self] in self?.opened.append($0) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func open() -> MainWindow {
        let window = windows.window(WindowID())
        window.didOpen()
        window.didBecomeKey()
        return window
    }

    private func save(_ spec: ConnectionSpec = sftp()) async throws -> ConnectionSpec {
        try await library.save(spec)
        try await library.setCertificatePin(pin, for: spec.id)
        return try #require(await library.contents.connections.first { $0.id == spec.id })
    }

    private func spec(_ left: Location, _ right: Location) -> SyncSpec {
        SyncSetup(left: left, right: right).spec
    }

    private func localSpec() throws -> SyncSpec { spec(try location("a"), try location("b")) }

    /// The right folder is on the server.
    private func serverSpec(_ server: ConnectionSpec) throws -> SyncSpec {
        spec(try location("a"), try location("srv", in: .connection(server.id)))
    }

    /// Saved, and known to the app.
    @discardableResult
    private func savePreset(_ spec: SyncSpec, as name: String) async throws -> SyncPresetID {
        let id = try await remote.saveSyncPreset(spec, as: name, replacing: false)
        try await until { remote.syncPreset(id)?.name == name }
        return id
    }

    private func session() throws -> SyncSessionModel {
        let id = try #require(opened.last)
        return try #require(sessions.session(id))
    }

    private func answerPage(of plan: SyncPlan) async throws {
        try await engine.next(.syncPlanPage(plan.id, page: 0)).reply(
            .syncPlanPage(SyncPlanPage(entries: [], hasMore: false)))
    }

    private func plan(_ spec: SyncSpec) -> SyncPlan {
        SyncPlan(
            id: SyncPlanID(), spec: spec, createdAt: Date(timeIntervalSince1970: 0), reconnectedDuringCompare: false,
            counts: .counting([SyncPlanEntry]()))
    }

    // MARK: - Commands

    @Test func theCommandOpensASessionWithTheFoldersOfTheTwoPanes() async throws {
        let window = open()
        window.model.panes.first.currentTab.navigate(to: try location("a"))
        window.model.panes.second.currentTab.navigate(to: try location("b"))
        // Left is the first pane, whichever is active.
        window.model.activePane = .second

        window.model.perform(.synchroniseFolders)

        #expect(opened.count == 1)
        let session = try session()
        #expect(session.id == opened[0])
        #expect(session.setup == SyncSetup(left: try location("a"), right: try location("b")))
        #expect(session.phase == .setup && session.presetID == nil)
        #expect(sessions.mainWindow(of: session.id) == window.model.id)
    }

    @Test func aPresetOpensASessionThatComparesAtOnce() async throws {
        let window = open()
        var spec = try localSpec()
        spec.mode = .mirror
        spec.compareBy = .sizeOnly
        let preset = try await savePreset(spec, as: "Backup")

        window.model.perform(.runSyncPreset(preset))

        let session = try session()
        #expect(session.phase == .comparing && session.presetID == preset)
        #expect(session.setup.spec == spec)
        let comparison = try await engine.nextComparison()
        #expect(comparison.spec == spec)
    }

    @Test func theSubmenuHasThePresetsInTheOrderOfTheLibrary() async throws {
        let window = open()
        let submenu = { window.model.commands(inSubmenu: "server.runSyncPreset") }
        #expect(submenu().isEmpty)

        let second = try await savePreset(try localSpec(), as: "Second")
        let first = try await savePreset(try localSpec(), as: "Archive")
        #expect(submenu() == [.runSyncPreset(second), .runSyncPreset(first)])

        try await remote.deleteSyncPreset(second)
        try await until { submenu() == [.runSyncPreset(first)] }
    }

    @Test func theCommandsAreEnabledWithSessionsAndNotUnderASheet() async throws {
        let window = open()
        let preset = try await savePreset(try localSpec(), as: "Backup")
        let commands = [Command.synchroniseFolders, .runSyncPreset(preset)]
        for command in commands {
            #expect(window.model.state(of: command) == .enabled)
            #expect(window.model.menuState(of: command) == .enabled)
        }
        #expect(window.model.state(of: .runSyncPreset(SyncPresetID())) == .disabled(.connectionUnknown))

        window.model.hasSheet = true
        for command in commands { #expect(window.model.menuState(of: command) == .disabled(.keyIsInUse)) }
        window.model.hasSheet = false

        // A pane that shows an archive does not disable it.
        window.model.panes.first.currentTab.navigate(
            to: try location("inside", in: .archive(container: try location("a.zip"))))
        for command in commands { #expect(window.model.state(of: command) == .enabled) }
    }

    @Test func withoutSessionsTheCommandsAreNotAvailable() throws {
        let none = MainWindows(arguments: [], services: testServices(InMemoryFileSystem(id: .local))) { _ in }
        #expect(none.sync == nil)
        let window = none.window(WindowID())
        for command in [Command.synchroniseFolders, .runSyncPreset(SyncPresetID())] {
            #expect(window.model.state(of: command) == .disabled(.notAvailableYet))
        }
    }

    // MARK: - Connecting

    @Test func aServerThatIsNotConnectedIsConnectedFirstForTheWindowOfTheSession() async throws {
        let server = try await save()
        let window = open()
        let preset = try await savePreset(try serverSpec(server), as: "Server")

        window.model.perform(.runSyncPreset(preset))

        let session = try session()
        let call = try await engine.next(.connect(server, certificatePin: pin))
        #expect(session.phase == .connecting(server.id))
        base.report(server, .connecting)
        let reply = base.ask(.password, server)
        _ = try await base.waitForQuestion(in: window.model.id)
        try base.type("typed", remember: false, in: window.model.id)
        _ = await reply.value
        base.report(server, .connected)
        call.reply(.done)
        try await engine.nextComparison().finish(plan(session.setup.spec))
        #expect(connects == 1)
    }

    @Test func whenThatWindowIsClosedTheFrontmostOneIsAsked() async throws {
        let server = try await save()
        let opener = open()
        let other = open()
        let front = open()
        front.didBecomeKey()
        opener.didBecomeKey()
        let preset = try await savePreset(try serverSpec(server), as: "Server")
        opener.model.perform(.runSyncPreset(preset))
        let session = try session()
        // The connect runs in a task, which has not started yet.
        front.didBecomeKey()
        opener.willClose()
        #expect(sessions.mainWindow(of: session.id) == front.model.id)

        let call = try await engine.next(.connect(server, certificatePin: pin))
        base.report(server, .connecting)
        let reply = base.ask(.password, server)
        _ = try await base.waitForQuestion(in: front.model.id)
        #expect(base.queue.prompt(in: other.model.id) == nil)
        reply.cancel()
        call.fail(.cancelled)
        try await until { session.phase == .setup }
    }

    @Test func withoutAMainWindowItConnectsInTheBackgroundAndTheErrorShowsInTheSyncWindow() async throws {
        let server = try await save()
        let window = open()
        let preset = try await savePreset(try serverSpec(server), as: "Server")
        window.model.perform(.runSyncPreset(preset))
        let session = try session()
        window.willClose()
        #expect(sessions.mainWindow(of: session.id) == nil)

        let call = try await engine.next(.connect(server, certificatePin: pin))
        base.report(server, .connecting)
        let reply = base.ask(.password, server)
        try await until { base.coordinator.needsAttention(server.id) }
        #expect(base.queue.prompt(in: base.window) == nil && base.queue.prompt(in: window.model.id) == nil)
        reply.cancel()
        call.fail(.timedOut)
        try await until { session.phase == .failed(.timedOut) }
    }

    @Test func aConnectionThatIsNotKnownIsAnErrorOfItsSide() async throws {
        let window = open()
        let preset = try await savePreset(try serverSpec(sftp()), as: "Gone")

        window.model.perform(.runSyncPreset(preset))

        let session = try session()
        try await until { session.phase == .setup }
        #expect(session.setupErrors == [.right: SyncSessionModel.unknownServer])
        #expect(connects == 0)
    }

    // MARK: - Capabilities and the end

    @Test func capabilitiesAreReadForALocalFolderAndAConnectedServerOnly() async throws {
        let server = try await save()
        base.connections.add(server.id)
        #expect(base.connections.change(server.id, to: .connected))
        let window = open()
        window.model.panes.first.currentTab.navigate(
            to: try location("inside", in: .archive(container: try location("a.zip"))))
        window.model.panes.second.currentTab.navigate(to: try location("srv", in: .connection(server.id)))

        window.model.perform(.synchroniseFolders)

        let session = try session()
        try await until { session.capabilities[.right] != nil }
        try await engine.settle()
        #expect(session.capabilities[.left] == nil)
    }

    @Test func closingASessionForgetsItAndDiscardsItsPlan() async throws {
        let window = open()
        let preset = try await savePreset(try localSpec(), as: "Backup")
        window.model.perform(.runSyncPreset(preset))
        let session = try session()
        let plan = plan(session.setup.spec)
        try await engine.nextComparison().finish(plan)
        try await answerPage(of: plan)
        try await until { session.preview?.isComplete == true }

        sessions.close(session.id)

        #expect(sessions.session(session.id) == nil && sessions.mainWindow(of: session.id) == nil)
        try await engine.next(.discardSyncPlan(plan.id)).reply(.done)
        sessions.close(session.id)
    }

    // MARK: - Presets

    @Test func aPresetIsSavedReplacedAndDeleted() async throws {
        let first = try localSpec()
        var second = first
        second.mode = .twoWay

        let id = try await savePreset(first, as: "Backup")
        await #expect(throws: RemoteConnections.PresetRefusal.nameIsTaken) {
            _ = try await self.remote.saveSyncPreset(second, as: " BACKUP\n", replacing: false)
        }
        await #expect(throws: RemoteConnections.PresetRefusal.nameIsEmpty) {
            _ = try await self.remote.saveSyncPreset(second, as: "  ", replacing: true)
        }
        #expect(SyncSpec(try #require(remote.syncPreset(id)).spec) == first)

        #expect(try await remote.saveSyncPreset(second, as: " backup ", replacing: true) == id)
        try await until { remote.syncPreset(id)?.name == "backup" }
        #expect(SyncSpec(try #require(remote.syncPreset(id)).spec) == second)
        #expect(remote.syncPresets.count == 1)

        try await remote.deleteSyncPreset(id)
        try await until { remote.syncPresets.isEmpty }
        #expect(await library.contents.syncPresets.isEmpty)
    }

    @Test func aPresetThatCannotBeWrittenIsRefused() async throws {
        let directory = folder.appendingPathComponent("damaged")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: directory.appendingPathComponent("sync-presets.json"))
        let damaged = try ConnectionLibrary(directory: directory)
        let remote = RemoteConnections(coordinator: base.coordinator, library: Task { damaged })

        await #expect(throws: RemoteConnections.PresetRefusal.notStored) {
            _ = try await remote.saveSyncPreset(self.localSpec(), as: "Backup", replacing: false)
        }
        await #expect(throws: RemoteConnections.PresetRefusal.notStored) {
            try await remote.deleteSyncPreset(SyncPresetID())
        }
    }
}
