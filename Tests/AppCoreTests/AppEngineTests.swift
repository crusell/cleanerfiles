import ConnectionStore
import Credentials
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window with /left and /right, whose watchers report nothing, and the engine of the app without a process.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_AppEngine {
    /// `AppEngine` is made before the windows, which need its queue.
    private final class Holder {
        var windows: MainWindows?
    }

    private let double = JobEngineDouble()
    private let updates = AsyncStream.makeStream(of: EngineUpdate.self)
    private let files = InMemoryFileSystem(id: .local)
    private let listed: ListingFileSystem
    private let keychain = InMemoryKeychain()
    private let coordinator: PromptCoordinator
    private let engine: AppEngine
    private let holder = Holder()
    private let window: MainWindow

    init() async throws {
        for folder in ["left", "right"] { try await files.createDirectory(path(folder)) }
        try await files.writeFile(path("left", "old"), Data())
        listed = ListingFileSystem(files)
        coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: ConnectionStates(), credentials: CredentialStore(keychain: keychain))
        engine = AppEngine(
            jobs: double.engine, updates: updates.stream, coordinator: coordinator,
            listings: { [holder] in holder.windows?.openListings ?? [] },
            directoriesChanged: { [holder] in holder.windows?.directoriesChanged($0) })
        let windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: testServices(listed), transfers: engine.transfers, prompts: engine.prompts,
            conflicts: engine.conflicts, coordinator: engine.coordinator
        ) { _ in }
        holder.windows = windows
        window = windows.window(UUID())
    }

    private var left: ListingModel { window.folders.first.tab.listing }
    private var right: ListingModel { window.folders.second.tab.listing }

    private func releaseAll() { for list in 1...12 { listed.release(3, ofList: list) } }

    private func loaded() async throws {
        releaseAll()
        try await until { left.state == .loaded && right.state == .loaded }
        // The updates of a listing reach the pane later.
        try await double.settle()
        #expect(listed.listCount == 2)
    }

    @Test("Nothing is asked before the start, and the queue once after it")
    func start() async throws {
        try await double.settle()
        #expect(double.requests.isEmpty)
        engine.start()
        engine.start()
        let id = UUID()
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running)]))
        try await double.settle()
        #expect(double.requests == [.listJobs])
        #expect(engine.transfers.order == [id])

        updates.continuation.yield(.status(.interrupted))
        try await until { engine.transfers.isWaitingForEngine }
    }

    enum Kind: CaseIterable { case known, unknown, hidden, stale }

    @Test(
        "What a job has written appears in the pane that shows the folder, and no other folder is read",
        arguments: Kind.allCases)
    func newFile(_ kind: Kind) async throws {
        try await loaded()
        engine.start()
        let id = UUID()
        let known =
            kind == .unknown
            ? [] : [transferJob(id, .running, revision: kind == .stale ? 9 : 0, shown: kind != .hidden)]
        try await double.next(.listJobs).reply(.jobs(known))
        try await double.settle()

        try await files.writeFile(path("left", "new"), Data())
        updates.continuation.yield(
            .event(
                transferChange(
                    id, .completed, revision: 5, directories: [try location("left"), try location("elsewhere")])))
        try await until { left.rows.names == ["new", "old"] }
        try await double.settle()
        #expect(listed.listCount == 3)
    }

    @Test("A question of the engine reaches the window")
    func question() async throws {
        window.didOpen()
        engine.start()
        let id = UUID()
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running, decisions: 1)]))
        try await until { engine.transfers.order == [id] }
        let conflict = Conflict(
            jobID: id, itemID: 1, kind: .fileExists, source: nil, destination: nil, remaining: 0)
        updates.continuation.yield(.event(.conflictRaised(conflict)))
        try await until { window.prompts?.prompt(in: window.model.id)?.content == .conflict(conflict) }
        #expect(window.conflicts === engine.conflicts)
    }

    @Test("The coordinator of the engine is the one that was given, and hears of its connections")
    func coordination() async throws {
        #expect(engine.coordinator === coordinator && window.coordinator === coordinator)
        #expect(engine.prompts === coordinator.prompts && window.prompts === coordinator.prompts)
        engine.start()
        let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
        let connecting = Task { try await engine.coordinator.connect(spec, isSaved: false, origin: .background) }
        let call = try await double.next(.connect(spec, certificatePin: nil))
        #expect(coordinator.connections.states == [spec.id: .connecting])
        updates.continuation.yield(
            .event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: .connected))))
        try await until { coordinator.connections.states == [spec.id: .connected] }
        call.reply(.done)
        try await connecting.value
    }

    @Test("The folder services of the app reach a connection through the engine, and this Mac as before")
    func remoteFolders() throws {
        // It launches nothing before its first request.
        let client = EngineClient(
            hello: Hello(sshAuthSock: nil, supportDirectory: "/x", cacheDirectory: "/x", settings: EngineSettings()),
            handler: coordinator)
        let engine = AppEngine(
            jobs: double.engine, updates: updates.stream, coordinator: coordinator, listings: { [] },
            directoriesChanged: { _ in }, fileSystems: AppEngine.fileSystems(of: client))
        let services = testServices(listed).reaching { engine.fileSystem(of: $0) }
        let id = ConnectionID()
        let remote = try #require(services.fileSystem(.connection(id)) as? RemoteFileSystem)
        #expect(remote.id == .connection(id))
        #expect(services.fileSystem(.local) is ListingFileSystem)
    }

    @Test("The launch notes the schema version and sweeps the Keychain, but not without the connections")
    func credentials() async throws {
        let name = "CleanerFilesTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = CredentialStore(keychain: keychain)
        let (kept, orphan) = (UUID(), UUID())
        for id in [kept, orphan] {
            let reference = try #require(
                CredentialReference.connection(id, protocol: .sftp, host: "example.org", port: nil, user: nil))
            try await store.save(Secret(bytes: [1]), for: reference, name: "Example")
        }
        // The library of this window cannot be read.
        await engine.prepareCredentials(defaults: defaults) { [windows = holder.windows!] in
            try await windows.savedConnections()
        }
        #expect(defaults.integer(forKey: "credentialsSchemaVersion") == 1)
        #expect(keychain.items.count == 2)
        await engine.prepareCredentials(defaults: defaults) { [kept] }
        #expect(keychain.items.count == 1)
    }

    @Test("The saved connections are those of the library")
    func savedConnections() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "CleanerFilesTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
        try await ConnectionLibrary(directory: folder).save(spec)
        let services = testServices(listed, library: { _ in try ConnectionLibrary(directory: folder) })
        let windows = MainWindows(arguments: [], services: services) { _ in }
        #expect(try await windows.savedConnections() == [spec.id])
    }

    @Test("A stale pin is deleted in the one library of the windows")
    func stalePin() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "CleanerFilesTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = ConnectionSpec(protocol: .ftp, host: "example.org")
        let pin = Data(repeating: 7, count: 32)
        let stored = try ConnectionLibrary(directory: folder)
        try await stored.save(spec)
        try await stored.storeCertificatePin(pin, acceptedFor: spec)
        let services = testServices(listed, library: { _ in try ConnectionLibrary(directory: folder) })
        // No window is asked for before the connect.
        _ = MainWindows(arguments: [], services: services, coordinator: coordinator) { _ in }
        let sidebar = try #require(coordinator.certificatePins)
        #expect(await sidebar.certificatePin(for: spec.id) == pin)

        engine.start()
        let connecting = Task {
            try await coordinator.connect(spec, isSaved: true, certificatePin: pin, origin: .background)
        }
        let call = try await double.next(.connect(spec, certificatePin: pin))
        updates.continuation.yield(.event(.certificatePinIsStale(spec.id)))
        for _ in 0..<5000 where await sidebar.certificatePin(for: spec.id) != nil {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await sidebar.certificatePin(for: spec.id) == nil)
        try await sidebar.storeCertificatePin(pin, acceptedFor: spec)
        #expect(try await ConnectionLibrary(directory: folder).certificatePin(for: spec.id) == pin)
        call.reply(.done)
        try await connecting.value
    }

    @Test("An acknowledgement of an unencrypted connection is in the one library of the windows")
    func acknowledgement() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "CleanerFilesTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = ConnectionSpec(protocol: .ftp, host: "example.org")
        try await ConnectionLibrary(directory: folder).save(spec)
        let services = testServices(listed, library: { _ in try ConnectionLibrary(directory: folder) })
        _ = MainWindows(arguments: [], services: services, coordinator: coordinator) { _ in }
        let store = try #require(coordinator.acknowledgements)
        #expect(await store.hasAcknowledgedUnencrypted(spec) == false)
        try await store.acknowledgeUnencrypted(acceptedFor: spec)
        #expect(await store.hasAcknowledgedUnencrypted(spec))
        #expect(try await ConnectionLibrary(directory: folder).hasAcknowledgedUnencrypted(spec))
    }

    @Test("A listing on this Mac goes on while the engine gets a new session")
    func renewedSession() async throws {
        engine.start()
        try await until { left.state == .loading && right.state == .loading }
        for status in [EngineStatus.running(HelloReply(processID: 1)), .idle, .starting, JobEngineDouble.running] {
            updates.continuation.yield(.status(status))
        }
        try await double.settle()
        #expect(left.state == .loading && right.state == .loading && listed.listCount == 2)
        try await loaded()
        #expect(left.rows.names == ["old"])
    }
}
