import AppCore
import AppKit
import Credentials
import EngineProtocol
import Foundation
import QuickLookUI
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// A pane on a server with the files photo.jpg and large.zip and the folder docs in /srv. No test shows the panel.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_QuickLookPlaceholder {
    private let spec = ConnectionSpec(name: "web01", protocol: .sftp, host: "example.org")
    private let states = ConnectionStates()
    private let coordinator: PromptCoordinator
    private let previews: QuickLookCache
    private let main: MainWindow
    private let windows: MainWindows
    private let content: ContentSplitViewController
    private let window: OffscreenWindow
    private let router: EngineEventRouter
    private let fetched = Recorder<Location>()
    /// What the next fetch ends with.
    private let results = Recorder<Result<String, VFSError>>()
    private let requests = Recorder<Request>()
    private var files = 0
    /// The index of the item that the panel shows.
    private var shown = 0

    private var tab: TabModel { main.model.panes.first.currentTab }

    init() async throws {
        let server = InMemoryFileSystem(id: .connection(spec.id))
        try await server.createDirectory(path("srv"))
        try await server.createDirectory(path("srv", "docs"))
        try await server.writeFile(path("srv", "photo.jpg"), Data(count: 2_000))
        try await server.writeFile(path("srv", "large.zip"), Data(count: 50_000_001))
        coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: states, credentials: CredentialStore(keychain: InMemoryKeychain()))
        coordinator.send = { [requests] in
            requests.append($0)
            return .done
        }
        let engine = JobEngine(
            send: { [requests] in
                requests.append($0)
                return .done
            }, status: { .idle }, renewSession: {}, allowRelaunch: {},
            fetchPreview: { [fetched, results] file, _ in
                let number = fetched.values.count
                fetched.append(file)
                while results.values.count <= number { try await Task.sleep(for: .milliseconds(1)) }
                return CachedFile(
                    path: try results.values[number].get(), snapshot: Snapshot(size: nil, modified: nil, etag: nil))
            })
        previews = QuickLookCache(engine: engine, connections: states)
        let windows = MainWindows(
            arguments: [], services: quietServices(server), coordinator: coordinator, previews: previews
        ) { _ in }
        self.windows = windows
        router = EngineEventRouter(connections: states) { [weak windows] in windows?.openListings ?? [] }
        main = windows.window(UUID())
        content = ContentSplitViewController(window: main, chrome: NoChrome())
        window = OffscreenWindow(showing: content)
        try await coordinator.connect(spec, isSaved: false, origin: .window(main.model.id))
        report(.connected)
        let tab = main.model.panes.first.currentTab
        tab.navigate(to: Location(fileSystem: .connection(spec.id), path: path("srv")))
        try await eventually { tab.listing.rows.order.count == 3 }
    }

    isolated deinit { window.close() }

    private func report(_ state: ConnectionState) {
        router.receive(.event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: state))))
    }

    private func items(at index: Int = 0) -> PreviewItems {
        shown = index
        return PreviewItems(
            pane: content.paneArea.panes[0], currentIndex: { [unowned self] in shown },
            onFile: { [weak self] in self?.files += 1 },
            onChange: { _, _ in })
    }

    private func select(_ names: String...) { tab.selection = Selection(names: Set(names.map(name))) }

    private func title(_ items: PreviewItems, _ index: Int) -> String? {
        items.previewPanel(nil, previewItemAt: index).previewItemTitle
    }

    private func url(_ items: PreviewItems, _ index: Int = 0) -> URL? {
        items.previewPanel(nil, previewItemAt: index).previewItemURL
    }

    @Test("The placeholder covers the panel until the file is here")
    func fetched() async throws {
        #expect(main.model.state(of: .quickLook).isEnabled)
        select("photo.jpg")
        let items = items()
        #expect(items.numberOfPreviewItems(in: nil) == 1)
        #expect(items.previewPanel(nil, previewItemAt: 0).previewItemTitle == "photo.jpg")
        #expect(url(items) == nil)
        #expect(!items.placeholder.isHidden && items.placeholder.title.stringValue == "photo.jpg")
        try await eventually { items.placeholder.button.title == "Cancel" }
        #expect(items.placeholder.details.stringValue == "Fetching preview from web01…")
        #expect(!items.placeholder.bar.isHidden && items.placeholder.bar.isIndeterminate)
        #expect(files == 0)

        results.append(.success("/cache/photo.jpg"))
        try await eventually { items.placeholder.isHidden }
        #expect(files == 1)
        #expect(url(items)?.path == "/cache/photo.jpg")
        items.close()
        try await eventually {
            self.requests.values.contains(
                .removeFromCache(self.fetched.values[0], purpose: .preview, discardingChanges: false))
        }
    }

    /// As macOS does while it loads the file. A getter of the main actor ends the app there.
    @Test("The panel can ask for the title and the file of an item on any thread, also before the file is here")
    func otherThreads() async throws {
        select("photo.jpg")
        let items = items()
        nonisolated(unsafe) let item = try #require(items.previewPanel(nil, previewItemAt: 0) as? NSObject)
        @concurrent nonisolated func ask(_ item: sending NSObject) async -> (title: String?, path: String?) {
            (
                item.value(forKey: "previewItemTitle") as? String,
                (item.value(forKey: "previewItemURL") as? URL)?.path(percentEncoded: false)
            )
        }
        #expect(await ask(item) == ("photo.jpg", nil))
        results.append(.success("/cache/photo.jpg"))
        try await eventually { self.files == 1 }
        #expect(await ask(item) == ("photo.jpg", "/cache/photo.jpg"))
    }

    @Test("An item that the panel keeps while the selection changes still gets its file")
    func keptItem() async throws {
        select("photo.jpg")
        let items = items()
        let kept = try #require(items.previewPanel(nil, previewItemAt: 0))
        try await eventually { self.fetched.values.count == 1 }
        select("photo.jpg", "large.zip")
        try await eventually { items.numberOfPreviewItems(in: nil) == 2 }
        let index = try #require((0..<2).first { self.title(items, $0) == "photo.jpg" })
        shown = index
        _ = items.previewPanel(nil, previewItemAt: index)
        results.append(.success("/cache/photo.jpg"))
        results.append(.success("/cache/photo.jpg"))
        try await eventually { kept.previewItemURL?.path == "/cache/photo.jpg" }
    }

    @Test("A large file is fetched after the button or Return")
    func large() async throws {
        select("large.zip")
        let items = items()
        let placeholder = items.placeholder
        #expect(placeholder.button.title == "Download and Preview")
        #expect(placeholder.details.stringValue.contains("50 MB · on web01\nPreviewing downloads the whole file."))
        #expect(items.previewPanel(nil, handle: TestKey.return.event(in: window)))
        try await eventually { placeholder.button.title == "Cancel" }
        #expect(!items.previewPanel(nil, handle: TestKey.return.event(in: window)), "Return cancels nothing")
        placeholder.button.sendAction(placeholder.button.action, to: placeholder.button.target)
        try await eventually { placeholder.button.title == "Download and Preview" }
        #expect(fetched.values.count == 1)
    }

    @Test("A failure says why, and the user can try again")
    func failure() async throws {
        results.append(.failure(.permissionDenied(path("srv", "photo.jpg"))))
        select("photo.jpg")
        let items = items()
        try await eventually { items.placeholder.title.stringValue == "Preview Unavailable" }
        #expect(
            items.placeholder.details.stringValue
                == "photo.jpg\nThe account or the location does not allow this.")
        #expect(items.placeholder.button.title == "Try Again")
    }

    @Test("Offline the details of the listing are shown, and the button connects again")
    func offline() async throws {
        report(.disconnected(.requested))
        select("photo.jpg")
        let items = items()
        #expect(items.placeholder.title.stringValue == "Preview Unavailable")
        #expect(items.placeholder.details.stringValue.hasPrefix("web01 is offline."))
        #expect(items.placeholder.details.stringValue.contains(2_000.formatted(.byteCount(style: .file))))
        #expect(items.placeholder.button.title == "Reconnect")
        let before = requests.values.count
        #expect(items.previewPanel(nil, handle: TestKey.return.event(in: window)))
        try await eventually { self.requests.values.dropFirst(before).contains { $0.isConnect } }
    }

    @Test("With nothing selected the folder is shown, and a folder is never fetched")
    func folders() async throws {
        let items = items()
        #expect(items.numberOfPreviewItems(in: nil) == 1)
        #expect(items.placeholder.title.stringValue == "srv")
        try await eventually { items.placeholder.details.stringValue == "3 items · on web01" }
        select("docs")
        try await eventually { items.placeholder.title.stringValue == "docs" }
        #expect(items.placeholder.button.isHidden && items.placeholder.bar.isHidden)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fetched.values.isEmpty)
    }

    @Test("Of several files only the one that is shown is fetched")
    func several() async throws {
        results.append(.success("/cache/photo.jpg"))
        select("docs", "large.zip", "photo.jpg")
        let items = items(at: 2)
        #expect(items.numberOfPreviewItems(in: nil) == 3)
        try await eventually { items.placeholder.isHidden }
        #expect(fetched.values.map(\.path) == [path("srv", "photo.jpg")])
    }
}

extension Request {
    fileprivate var isConnect: Bool { if case .connect = self { true } else { false } }
}
