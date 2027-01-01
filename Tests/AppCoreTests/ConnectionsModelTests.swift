import ConnectionStore
import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The model of the Connections window as `MainWindows` builds it, with one main window on /left and /right, a library
/// in a temporary folder and the engine of `CoordinatorFixture`.
@MainActor
final class ConnectionsFixture {
    let base = CoordinatorFixture()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-connections-\(UUID().uuidString)")
    let windows: MainWindows
    let window: MainWindow
    let model: ConnectionsModel
    /// The local folders that a pane was asked to find.
    let searched = Recorder<String>()

    var engine: JobEngineDouble { base.engine }
    var list: ConnectionListModel { model.list }

    /// `found`: the local folders that exist, as typed paths.
    init(found: Set<String> = [], didOpen: Bool = true) async throws {
        let directory = folder.appendingPathComponent("library")
        var services = testServices(
            InMemoryFileSystem(id: .local), home: try path("home"),
            library: { _ in try ConnectionLibrary(directory: directory) })
        services.findFolder = { [searched] path, _ in
            searched.append(path.typed)
            return found.contains(path.typed) ? FoundFolder(path: path, bookmark: nil) : nil
        }
        windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"], services: services,
            prompts: base.queue, coordinator: base.coordinator
        ) { _ in }
        window = windows.window(WindowID())
        if didOpen {
            window.didOpen()
            base.queue.windowBecameFront(window.model.id)
        }
        model = try #require(windows.connections)
        try await until { model.list.status == .ready }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var locations: [Location] {
        [window.model.panes.first.currentTab.location, window.model.panes.second.currentTab.location]
    }

    /// The connect, stat and disconnect requests so far.
    var sessionRequests: [Request] {
        engine.requests.filter {
            switch $0 {
            case .connect, .disconnect, .stat: true
            default: false
            }
        }
    }

    func library() async throws -> ConnectionLibrary { try #require(await list.library.value) }

    /// What a library that reads the files anew has.
    func inFiles() async throws -> LibraryContents {
        let library = try ConnectionLibrary(directory: folder.appendingPathComponent("library"))
        return await library.contents
    }

    /// Saves the connection and returns it as stored.
    @discardableResult
    func save(_ spec: ConnectionSpec) async throws -> ConnectionSpec {
        let library = try await library()
        try await library.save(spec)
        try await until { list.connection(spec.id) != nil }
        return try #require(list.connection(spec.id))
    }

    func select(_ id: ConnectionID) async throws -> ConnectionEditorModel {
        list.selection = [id]
        try await until { model.editor?.draft.id == id }
        return try #require(model.editor)
    }

    /// Connects and waits for the request. The engine reports `connecting`.
    func connect(_ spec: ConnectionSpec) async throws -> (done: Task<Void, Never>, call: JobEngineDouble.Call) {
        let done = Task { await model.connect(spec.id) }
        let call = try await engine.next(.connect(spec, certificatePin: nil))
        #expect(model.connecting == spec.id)
        base.report(spec, .connecting)
        return (done, call)
    }

    func succeed(_ spec: ConnectionSpec) async throws {
        let (done, call) = try await connect(spec)
        base.report(spec, .connected)
        call.reply(.done)
        await done.value
    }
}

private func remote(_ spec: ConnectionSpec, _ components: String...) throws -> Location {
    Location(fileSystem: .connection(spec.id), path: try VFSPath(components: components.map(name)))
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ConnectionEditorOpening {
    // MARK: - Connect

    @Test("The active pane goes to the initial folder, or to the root", arguments: [nil, "/srv//www/"])
    func initialFolder(_ initial: String?) async throws {
        let fixture = try await ConnectionsFixture()
        var spec = sftp()
        spec.initialPath = initial
        spec = try await fixture.save(spec)
        try await fixture.succeed(spec)
        let folder = initial == nil ? try remote(spec) : try remote(spec, "srv", "www")
        #expect(fixture.locations == [folder, try location("right")])
        #expect(fixture.model.connecting == nil && fixture.model.connectFailure(of: spec.id) == nil)
        #expect(fixture.searched.values.isEmpty)
    }

    @Test("The active pane is the one that was active, and the other one gets the Local Folder")
    func activePane() async throws {
        let fixture = try await ConnectionsFixture(found: ["/home/site"])
        var spec = sftp()
        spec.localFolder = "~/site"
        spec = try await fixture.save(spec)
        fixture.window.model.perform(.switchPane)
        try await fixture.succeed(spec)
        #expect(fixture.locations == [try location("home", "site"), try remote(spec)])
    }

    @Test(
        "The other pane goes to the Local Folder, or stays when there is no such folder",
        arguments: [("~/site", "/home/site", true), ("/data/x", "/data/x", true), ("~/gone", "/home/gone", false)])
    func localFolder(_ text: String, path: String, exists: Bool) async throws {
        let fixture = try await ConnectionsFixture(found: exists ? [path] : [])
        var spec = sftp()
        spec.localFolder = text
        spec = try await fixture.save(spec)
        try await fixture.succeed(spec)
        let components = path.split(separator: "/").map { name("\($0)") }
        let other =
            exists ? Location(fileSystem: .local, path: try VFSPath(components: components)) : try location("right")
        #expect(fixture.locations == [try remote(spec), other])
        #expect(fixture.searched.values == [path])
    }

    @Test("A pane that has gone elsewhere meanwhile is left alone")
    func gone() async throws {
        let fixture = try await ConnectionsFixture(found: ["/home/site"])
        var spec = sftp()
        spec.localFolder = "~/site"
        spec = try await fixture.save(spec)
        let (done, call) = try await fixture.connect(spec)
        fixture.window.model.panes.first.currentTab.navigate(to: try location("elsewhere"))
        fixture.base.report(spec, .connected)
        call.reply(.done)
        await done.value
        #expect(fixture.locations == [try location("elsewhere"), try location("home", "site")])
    }

    @Test("A connect that fails navigates nothing and says why; a cancelled one says nothing")
    func failure() async throws {
        let fixture = try await ConnectionsFixture(found: ["/home/site"])
        var spec = sftp()
        spec.localFolder = "~/site"
        spec = try await fixture.save(spec)
        let before = fixture.locations
        for error in [VFSError.timedOut, .cancelled] {
            let (done, call) = try await fixture.connect(spec)
            call.fail(error)
            await done.value
            #expect(fixture.model.connectFailure(of: spec.id) == (error == .cancelled ? nil : error))
            #expect(fixture.model.connecting == nil)
            #expect(fixture.locations == before && fixture.searched.values.isEmpty)
        }
        let (done, call) = try await fixture.connect(spec)
        call.fail(.timedOut)
        await done.value
        fixture.model.dismissConnectFailure(of: spec.id)
        #expect(fixture.model.connectFailure(of: spec.id) == nil)
    }

    @Test("Connect selects its connection, and a failure is never that of the one that is selected meanwhile")
    func failureOfAnother() async throws {
        let fixture = try await ConnectionsFixture()
        let (spec, other) = (try await fixture.save(sftp()), try await fixture.save(sftp()))
        _ = try await fixture.select(other.id)
        // As from the context menu of a row that is not selected.
        let (done, call) = try await fixture.connect(spec)
        try await until { fixture.model.editor?.draft.id == spec.id }

        _ = try await fixture.select(other.id)
        call.fail(.hostNotFound("gone"))
        await done.value
        #expect(fixture.list.selection == [other.id])
        #expect(fixture.model.connectFailure(of: other.id) == nil)
        fixture.model.dismissConnectFailure(of: other.id)
        #expect(fixture.model.connectFailure(of: spec.id) == .hostNotFound("gone"))
    }

    @Test("The questions of Connect belong to the frontmost main window")
    func questions() async throws {
        let fixture = try await ConnectionsFixture()
        let spec = try await fixture.save(sftp())
        let front = fixture.windows.window(WindowID())
        front.didOpen()
        front.didBecomeKey()
        #expect(fixture.model.target == front.model.id)
        let (done, call) = try await fixture.connect(spec)
        let request = HostKeyRequest(
            connection: spec.id, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
            state: .unknown)
        let decision = Task { [coordinator = fixture.base.coordinator] in await coordinator.confirmHostKey(request) }
        try await until { fixture.base.queue.prompt(in: front.model.id) != nil }
        #expect(fixture.base.queue.prompt(in: fixture.window.model.id) == nil)
        let prompt = try #require(fixture.base.queue.prompt(in: front.model.id))
        fixture.base.queue.answer(prompt.id, with: .cancel)
        #expect(await decision.value == .cancel)
        call.fail(.cancelled)
        await done.value
    }

    @Test("Without a main window nothing is connected")
    func noWindow() async throws {
        let fixture = try await ConnectionsFixture(didOpen: false)
        let spec = try await fixture.save(sftp())
        #expect(fixture.model.target == nil)
        await fixture.model.connect(spec.id)
        try await fixture.engine.settle()
        #expect(fixture.sessionRequests.isEmpty)
    }

    // MARK: - The editor

    @Test("The sidebar and the editor use one library")
    func oneLibrary() async throws {
        let fixture = try await ConnectionsFixture()
        let favourite = fixture.folder.appendingPathComponent("favourite")
        try FileManager.default.createDirectory(at: favourite, withIntermediateDirectories: true)
        let components = favourite.path.split(separator: "/").map { name("\($0)") }
        let place = Location(fileSystem: .local, path: try VFSPath(components: components))
        try await until { fixture.window.sidebar.canAddFavourite(place) }
        await fixture.window.sidebar.addFavourite(place)

        fixture.model.add(.sftp)
        try await until { fixture.model.editor != nil }
        let editor = try #require(fixture.model.editor)
        editor.type("example.org", in: .host)
        await fixture.model.close()

        let stored = try await fixture.inFiles()
        #expect(stored.favourites.contains { $0.location == place })
        #expect(stored.connections.map(\.host) == ["example.org"])
    }

    @Test("A new connection becomes the selection once it is saved, and keeps its editor")
    func newConnection() async throws {
        let fixture = try await ConnectionsFixture()
        let old = try await fixture.save(sftp())
        _ = try await fixture.select(old.id)
        fixture.model.add(.sftp)
        try await until { fixture.model.editor?.isSaved == false }
        let editor = try #require(fixture.model.editor)
        #expect(fixture.list.selection.isEmpty && editor.draft.host.isEmpty)
        editor.type("new.example.org", in: .host)
        editor.commit(.host)
        try await until { fixture.list.selection == [editor.draft.id] }
        try await until { fixture.list.connection(editor.draft.id) != nil }
        #expect(fixture.model.editor === editor)

        await fixture.list.delete([editor.draft.id])
        try await until { fixture.model.editor == nil }
        #expect(fixture.list.connection(old.id) != nil)
    }

    @Test("Typed text is saved when the selection changes and by close, and nothing is connected or disconnected")
    func typedText() async throws {
        let fixture = try await ConnectionsFixture()
        let first = try await fixture.save(sftp())
        let second = try await fixture.save(sftp(host: "second.example.org"))
        let editor = try await fixture.select(first.id)
        editor.type("Renamed", in: .name)
        _ = try await fixture.select(second.id)
        try await until { fixture.list.connection(first.id)?.name == "Renamed" }
        #expect(try await fixture.select(first.id) === editor)

        fixture.list.selection = [first.id, second.id]
        try await until { fixture.model.editor == nil }

        let again = try await fixture.select(second.id)
        again.type("changed.example.org", in: .host)
        await fixture.model.close()
        #expect(try await fixture.inFiles().connections.map(\.host).contains("changed.example.org"))
        try await fixture.engine.settle()
        #expect(fixture.sessionRequests.isEmpty)
    }

    @Test("Undo never changes a connection that is not shown")
    func undoOfAnother() async throws {
        let fixture = try await ConnectionsFixture()
        let first = try await fixture.save(sftp())
        let second = try await fixture.save(sftp(host: "second.example.org"))
        // As in a window, where each event is a step.
        let undo = UndoManager()
        let editor = try await fixture.select(first.id)
        editor.undoManager = undo
        editor.type("changed.example.org", in: .host)
        editor.commit(.host)
        #expect(undo.canUndo)
        editor.type("Renamed", in: .name)
        _ = try await fixture.select(second.id)
        #expect(!undo.canUndo)
        try await until { fixture.list.connection(first.id)?.name == "Renamed" }
        undo.undo()
        await fixture.model.close()
        #expect(try await fixture.inFiles().connections.map(\.host).contains("changed.example.org"))
    }

    @Test("A star and a group that are set in the list show in the editor")
    func follows() async throws {
        let fixture = try await ConnectionsFixture()
        let spec = try await fixture.save(sftp())
        let editor = try await fixture.select(spec.id)
        let group = try #require(await fixture.list.addGroup(named: "Work"))
        await fixture.list.toggleFavourite(spec.id)
        await fixture.list.move([spec.id], toGroup: group, before: nil)
        try await until { editor.draft.isFavourite && editor.draft.groupID == group }
        #expect(fixture.model.editor === editor)
    }

    // MARK: - SSH configuration

    @Test("The aliases come from the engine, and are empty when it cannot tell")
    func aliases() async throws {
        let fixture = try await ConnectionsFixture()
        for reply in [["one", "two"], nil] {
            let load = Task { await fixture.model.loadSSHAliases() }
            let call = try await fixture.engine.next(.listSSHConfigHosts)
            if let reply { call.reply(.sshConfigHosts(reply)) } else { call.fail(.connectionLost) }
            await load.value
            #expect(fixture.model.sshAliases == reply ?? [])
        }
        let read = Task { try await fixture.model.readSSHHosts() }
        try await fixture.engine.next(.listSSHConfigHosts).reply(.sshConfigHosts(["one"]))
        #expect(try await read.value.found.map(\.host) == ["one"])
    }
}
