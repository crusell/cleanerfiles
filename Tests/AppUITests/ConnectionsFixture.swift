import ConnectionStore
import Credentials
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

/// An engine that answers each request with what the test says, and records all of them.
final class ScriptedEngine: Sendable {
    private struct State {
        var requests: [Request] = []
        var answer: @Sendable (Request) throws -> Reply = { _ in .done }
    }

    private let state = Mutex(State())

    var requests: [Request] { state.withLock { $0.requests } }

    var answer: @Sendable (Request) throws -> Reply {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                let answer = state.withLock { state in
                    state.requests.append(request)
                    return state.answer
                }
                return try answer(request)
            }, status: { .idle }, renewSession: {}, allowRelaunch: {})
    }
}

/// The model of the Connections window as `MainWindows` builds it, with one main window that is never shown, a library
/// in a temporary folder, the in-memory keychain and a scripted engine.
@MainActor final class ConnectionsFixture {
    let engine = ScriptedEngine()
    let keychain = InMemoryKeychain()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-editor-\(UUID().uuidString)")
    let coordinator: PromptCoordinator
    let windows: MainWindows
    let window: MainWindow
    let model: ConnectionsModel

    var list: ConnectionListModel { model.list }

    init() async throws {
        let prompts = PromptQueue(clock: ManualClock())
        coordinator = PromptCoordinator(
            prompts: prompts, connections: ConnectionStates(), credentials: CredentialStore(keychain: keychain))
        coordinator.send = engine.engine.send
        let files = InMemoryFileSystem(id: .local)
        let directory = folder.appendingPathComponent("library")
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            library: { _ in try ConnectionLibrary(directory: directory) },
            search: { _ in AsyncStream { $0.finish() } })
        windows = MainWindows(arguments: [], services: services, prompts: prompts, coordinator: coordinator) { _ in }
        window = windows.window(UUID())
        window.didOpen()
        model = try #require(windows.connections)
        try await wait("The library") { model.list.status == .ready }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// What the file of the saved connections has now.
    func stored() async throws -> [ConnectionSpec] {
        let library = try ConnectionLibrary(directory: folder.appendingPathComponent("library"))
        return await library.contents.connections
    }

    /// Saves and selects the connection.
    func editor(_ spec: ConnectionSpec) async throws -> ConnectionEditorModel {
        let library = try #require(await list.library.value)
        try await library.save(spec)
        try await wait("The connection in the list") { list.connection(spec.id) != nil }
        list.selection = [spec.id]
        try await wait("The editor") { model.editor?.draft.id == spec.id }
        return try #require(model.editor)
    }
}
