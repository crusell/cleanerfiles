import AppCore
import AppKit
import Credentials
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// A pane on a server with two files and a folder. No app is opened.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_RemoteEditPane {
    private let spec = ConnectionSpec(name: "web01", protocol: .sftp, host: "example.org")
    private let edits: RemoteEditRegistry
    private let main: MainWindow
    private let windows: MainWindows
    private let window: OffscreenWindow
    private let content: ContentSplitViewController
    private let router: EngineEventRouter
    private let requests = Recorder<Request>()
    private let gate = Recorder<Void>()
    private let cache = FileManager.default.temporaryDirectory.appending(path: "RemoteEditPane-\(UUID())")

    private var tab: TabModel { main.model.panes.first.currentTab }
    private var status: String { content.paneArea.panes[0].statusBar.label.stringValue }

    init() async throws {
        let server = InMemoryFileSystem(id: .connection(spec.id))
        try await server.createDirectory(path("docs"))
        try await server.writeFile(path("a.txt"), Data("a".utf8))
        try await server.writeFile(path("b.txt"), Data("b".utf8))
        let states = ConnectionStates()
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: states, credentials: CredentialStore(keychain: InMemoryKeychain()))
        let send: @Sendable (Request) async throws -> Reply = { [requests, gate, cache] request in
            requests.append(request)
            guard case .fetchToCache(let file, .edit, _) = request else { return .done }
            while gate.values.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
            let copy = cache.appending(path: file.path.components.last!.display)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: copy)
            return .cachedFile(
                CachedFile(
                    path: copy.path(percentEncoded: false), snapshot: Snapshot(size: 1, modified: nil, etag: nil)))
        }
        coordinator.send = send
        let engine = JobEngine(
            send: send, status: { .idle }, renewSession: {}, allowRelaunch: {})
        let transfers = TransferQueueModel(engine: engine)
        edits = RemoteEditRegistry(
            engine: engine, transfers: transfers, connections: states,
            system: RemoteEditSystem(
                open: { _, _ in EditorApp(bundleID: "test.editor", name: "Editor") }, isRunning: { _ in true },
                reveal: { _ in }, watch: { _ in AsyncStream { _ in } }),
            stat: { try await server.stat($0.path, followSymlinks: $1) }, store: nil)
        let windows = MainWindows(
            arguments: [], services: quietServices(server), transfers: transfers, coordinator: coordinator,
            remoteEdits: edits
        ) { _ in }
        self.windows = windows
        router = EngineEventRouter(connections: states) { [weak windows] in windows?.openListings ?? [] }
        main = windows.window(UUID())
        content = ContentSplitViewController(window: main, chrome: NoChrome())
        window = OffscreenWindow(showing: content)
        try await coordinator.connect(spec, isSaved: false, origin: .window(main.model.id))
        router.receive(
            .event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: .connected))))
        let tab = main.model.panes.first.currentTab
        tab.navigate(to: Location(fileSystem: .connection(spec.id), path: .root))
        try await eventually { tab.listing.rows.order.count == 3 }
    }

    isolated deinit {
        window.close()
        try? FileManager.default.removeItem(at: cache)
    }

    private func select(_ names: String...) { tab.selection = Selection(names: Set(names.map(name))) }

    private func accessories() -> [String: ItemAccessory] {
        guard let list = content.paneArea.panes[0].fileViewController as? ListViewController else { return [:] }
        window.layoutIfNeeded()
        let cells = (0..<list.table.numberOfRows).compactMap {
            (list.table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? ListCellView)?.content
        }
        return Dictionary(
            cells.compactMap { cell in cell.accessory.map { (cell.text, $0) } }, uniquingKeysWith: { first, _ in first }
        )
    }

    @Test("F4 needs one item of a server")
    func command() throws {
        let model = main.model
        #expect(model.state(of: .editInExternalEditor) == .disabled(.nothingSelected))
        select("a.txt", "b.txt")
        #expect(model.state(of: .editInExternalEditor) == .disabled(.severalSelected))
        select("a.txt")
        #expect(model.state(of: .editInExternalEditor).isEnabled)
        router.receive(
            .event(
                .connectionStateChanged(
                    ConnectionStateChange(connection: spec.id, state: .disconnected(.failed(.connectionLost))))))
        #expect(model.state(of: .editInExternalEditor) == .disabled(.notConnected))
        tab.navigate(to: Location(fileSystem: .local, path: .root))
        #expect(model.state(of: .editInExternalEditor) == .disabled(.notOnServer))
    }

    @Test("The row and the status bar say that the file is opened, and then that it is edited")
    func indicators() async throws {
        #expect(accessories().isEmpty)
        select("a.txt")
        main.model.perform(.editInExternalEditor)
        try await eventually { self.accessories() == ["a.txt": .edit(.busy)] }
        try await eventually { self.status.hasPrefix("Opening “") }
        gate.append(())
        try await eventually { self.accessories() == ["a.txt": .edit(.editing)] }
        try await eventually { self.status.hasSuffix(" · 1 file being edited") }
        #expect(status.hasPrefix("3 items"))
        edits.stop(try #require(edits.sessions.first))
        try await eventually { self.accessories().isEmpty && self.status.hasPrefix("3 items") }
        try await eventually { !self.status.contains("edited") }
    }

    @Test("A folder cannot be edited")
    func folder() async throws {
        gate.append(())
        select("docs")
        main.model.perform(.editInExternalEditor)
        try await eventually { self.edits.prompt != nil }
        #expect(edits.prompt == .cannotOpen(name: "docs", .isADirectory(path("docs"))))
    }

    @Test("Disconnect waits for what becomes of the changes")
    func disconnect() async throws {
        gate.append(())
        select("a.txt")
        main.model.perform(.editInExternalEditor)
        try await eventually { self.edits.sessions.first?.state == .watching }
        try Data("mine".utf8).write(to: cache.appending(path: "a.txt"))
        main.model.perform(.disconnect)
        try await eventually { self.edits.prompt == .unsent(names: ["a.txt"]) }
        edits.answer(.cancel)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!requests.values.contains(.disconnect(spec.id)))
        main.model.perform(.disconnect)
        try await eventually { self.edits.prompt != nil }
        edits.answer(.discard)
        try await eventually { self.requests.values.contains(.disconnect(self.spec.id)) }
        #expect(edits.sessions.isEmpty)
    }
}
