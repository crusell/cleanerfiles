import AppKit
import Credentials
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// Marks its state views, and names the commands by their id.
private final class MarkedChrome: PaneChromeProvider {
    private(set) var asked: [PaneState] = []
    var isPlain = false

    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { isPlain && fileSystem != .local }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }
    func contextMenuTitle(for id: String, hasTrash: Bool) -> String { "title of \(id)" }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        asked.append(state)
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.identifier = NSUserInterfaceItemIdentifier("state")
        return controller
    }
}

/// A window whose panes are at /home on the Mac, and two servers, each with the folder /srv and a file in it. The engine
/// answers every request at once; what it reports, the test writes.
@MainActor
private final class Servers {
    let requests = Recorder<Request>()
    let first = Servers.spec("Example", host: "one.example.org")
    let second = Servers.spec("Other", host: "two.example.org")
    let chrome = MarkedChrome()
    private let coordinator: PromptCoordinator
    private let router: EngineEventRouter
    let main: MainWindow
    let controller: PaneViewController
    let window: OffscreenWindow
    private(set) var menus: [NSMenu] = []

    var model: WindowModel { main.model }
    var pathBar: PathBarViewController { controller.pathBar }
    var badge: ConnectionBadgeButton { pathBar.badge }
    var crumbs: [String] { pathBar.pathControl.pathItems.map(\.title) }
    var alpha: CGFloat? { controller.fileViewController?.view.alphaValue }
    var stateView: NSView? {
        controller.container.subviews.first { $0.identifier?.rawValue == "state" }
    }

    private static func spec(_ name: String, host: String) -> ConnectionSpec {
        var spec = ConnectionSpec(name: name, protocol: .sftp, host: host)
        spec.user = "demo"
        spec.options = .sftp(SFTPOptions())
        return spec
    }

    init() async throws {
        let local = InMemoryFileSystem(id: .local)
        try await local.createDirectory(PaneUITests.path("home"))
        var servers: [ConnectionID: InMemoryFileSystem] = [:]
        for spec in [first, second] {
            let files = InMemoryFileSystem(id: .connection(spec.id))
            try await files.createDirectory(PaneUITests.path("srv"))
            try await files.writeFile(PaneUITests.path("srv", "readme"), Data("x".utf8))
            servers[spec.id] = files
        }
        let states = ConnectionStates()
        coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: states, credentials: CredentialStore(keychain: InMemoryKeychain()))
        coordinator.send = { [requests] request in
            requests.append(request)
            return .done
        }
        var services = quietServices(local).reaching { [servers] in servers[$0] ?? local }
        services.homeFolder = PaneUITests.path("home")
        let windows = MainWindows(arguments: [], services: services, coordinator: coordinator) { _ in }
        router = EngineEventRouter(connections: states) { [weak windows] in windows?.openListings ?? [] }
        main = windows.window(UUID())
        controller = PaneViewController(folder: main.folder(.first), chrome: chrome)
        window = OffscreenWindow(showing: controller, size: NSSize(width: 600, height: 400))
        pathBar.popUp = { [unowned self] menu, _ in menus.append(menu) }
        pathBar.differentiatesWithoutColour = { false }
        pathBar.reducesMotion = { false }
        self.windows = windows
    }

    private var windows: MainWindows?

    func close() { window.close() }

    func report(_ spec: ConnectionSpec, _ states: ConnectionState...) {
        for state in states {
            router.receive(
                .event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: state))))
        }
    }

    /// Asks for the connection, which is then connecting.
    func begin(_ spec: ConnectionSpec) async throws {
        try await coordinator.connect(spec, isSaved: false, origin: .window(model.id))
    }

    func go(to spec: ConnectionSpec, _ side: PaneSide = .first) {
        model.pane(side).currentTab.navigate(
            to: Location(fileSystem: .connection(spec.id), path: PaneUITests.path("srv")))
    }

    /// Connected, with /srv read and shown in the first pane.
    func show(_ spec: ConnectionSpec) async throws {
        try await begin(spec)
        report(spec, .connected)
        go(to: spec)
        try await eventually { main.folder(.first).summary.state == .content && badge.title == "Connected" }
        window.update()
    }

    /// Sends the control's action, as `press` does elsewhere.
    func pressBadge() {
        badge.sendAction(badge.action, to: badge.target)
    }

    func choose(_ title: String) throws {
        let item = try #require(menus.last?.items.first { $0.title == title })
        NSApplication.shared.sendAction(try #require(item.action), to: item.target, from: item)
    }

    var enabled: [String: Bool] {
        Dictionary(uniqueKeysWithValues: (menus.last?.items ?? []).map { ($0.title, $0.isEnabled) })
    }
}

private let disconnect = "title of server.disconnect"
private let reconnect = "title of server.reconnect"
private let copyURL = "title of edit.copyURL"
private let terminal = "title of server.openTerminalHere"

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ConnectionBadge {
    struct Case: CustomTestStringConvertible, Sendable {
        let state: ConnectionState?
        let symbol: String
        let text: String
        let colour: NSColor
        var pulses = false
        var testDescription: String { "\(String(describing: state))" }
    }

    nonisolated static let cases: [Case] = {
        func circle(_ state: ConnectionState?, _ text: String, _ colour: NSColor, pulses: Bool = false) -> Case {
            Case(state: state, symbol: "circle.fill", text: text, colour: colour, pulses: pulses)
        }
        func hollow(_ state: ConnectionState?, _ text: String) -> Case {
            Case(state: state, symbol: "circle", text: text, colour: .secondaryLabelColor)
        }
        return [
            hollow(nil, "Not connected"),
            circle(.connected, "Connected", .systemGreen),
            circle(.connecting, "Connecting", .systemOrange, pulses: true),
            circle(.reconnecting(attempt: 2), "Reconnecting", .systemOrange, pulses: true),
            circle(.disconnected(.engineRestarted), "Reconnecting", .systemOrange, pulses: true),
            circle(.disconnected(.failed(.connectionLost)), "Offline", .systemRed),
            circle(.disconnected(.failed(.hostKeyRejected)), "Offline", .systemRed),
            hollow(.disconnected(.requested), "Disconnected"),
            hollow(.disconnected(.idle), "Disconnected"),
            hollow(.disconnected(.failed(.cancelled)), "Disconnected"),
        ]
    }()

    @Test("On an unencrypted connection the path ends before the indicator, and that before the badge")
    func besideTheIndicator() async throws {
        let servers = try await Servers()
        defer { servers.close() }
        servers.chrome.isPlain = true
        try await servers.show(servers.first)
        let bar = servers.pathBar
        try await eventually { !bar.indicator.isHidden }
        servers.window.update()
        #expect(bar.badge.frame.maxX == bar.view.bounds.maxX - 8)
        let indicator = bar.indicator.frame(in: bar.view)
        #expect(indicator.maxX < bar.badge.frame.minX)
        #expect(bar.pathControl.frame.width > 0 && bar.pathControl.frame.maxX < indicator.minX)
    }

    @Test("Each state has its symbol, colour and text, and pulses only with motion", arguments: cases)
    func appearance(_ expected: Case) {
        let badge = ConnectionBadge(expected.state, differentiatesWithoutColour: false, reducesMotion: false)
        #expect(badge.symbol == expected.symbol && badge.text == expected.text)
        #expect(badge.colour == expected.colour && badge.pulses == expected.pulses)
        #expect(!ConnectionBadge(expected.state, differentiatesWithoutColour: false, reducesMotion: true).pulses)
        let differentiated = ConnectionBadge(
            expected.state, differentiatesWithoutColour: true, reducesMotion: false)
        #expect(differentiated.symbol == (expected.text == "Offline" ? "exclamationmark.circle.fill" : expected.symbol))
    }

    @Test("A folder on the Mac has no badge, and its crumbs the whole width; one on a server shows both")
    func pathBarWidth() async throws {
        let app = try await Servers()
        defer { app.close() }
        let bar = app.pathBar.view
        app.window.update()
        #expect(app.badge.isHidden && app.crumbs == ["/", "home"])
        #expect(app.pathBar.pathControl.frame.width == bar.bounds.width - 16)

        try await app.show(app.first)
        #expect(!app.badge.isHidden && app.crumbs == ["Example", "srv"])
        #expect(app.badge.frame.maxX == bar.bounds.width - 8)
        #expect(app.pathBar.pathControl.frame.maxX <= app.badge.frame.minX)
        #expect(app.badge.accessibilityLabel() == "Example, Connected")
        #expect(app.badge.accessibilityIdentifier() == "pane.connection")
        #expect(!app.badge.refusesFirstResponder)

        // The field of Go to Folder takes the place of the whole bar.
        app.pathBar.beginGoToFolder()
        app.window.update()
        #expect(app.badge.isHidden && app.pathBar.field.frame.width == bar.bounds.width - 16)
        // The pane sets it at every change of its folder.
        let connection = app.pathBar.connection
        app.pathBar.connection = connection
        try #require(app.pathBar.field.currentEditor() as? NSTextView)
            .doCommand(by: #selector(NSResponder.cancelOperation))
        app.window.update()
        #expect(!app.badge.isHidden && app.pathBar.pathControl.frame.maxX <= app.badge.frame.minX)

        app.model.pane(.first).currentTab.goBack()
        try await eventually { app.badge.isHidden }
        app.window.update()
        #expect(app.pathBar.pathControl.frame.width == bar.bounds.width - 16)
    }

    @Test("The badge follows the connection, and a connection that is not known is / and Not connected")
    func follows() async throws {
        let app = try await Servers()
        defer { app.close() }
        app.go(to: app.first)
        try await eventually { !app.badge.isHidden && app.badge.title == "Not connected" }
        #expect(app.crumbs == ["/", "srv"] && app.badge.accessibilityLabel() == "Not connected")

        try await app.begin(app.first)
        try await eventually { app.badge.title == "Connecting" && app.crumbs == ["Example", "srv"] }
        app.report(app.first, .connected)
        try await eventually { app.badge.title == "Connected" }
        app.report(app.first, .reconnecting(attempt: 1))
        try await eventually { app.badge.accessibilityLabel() == "Example, Reconnecting" }
    }

    @Test("The menu is enabled as the commands say, and acts on this pane, also when the other one was active")
    func menu() async throws {
        let app = try await Servers()
        defer { app.close() }
        try await app.show(app.first)
        try await app.begin(app.second)
        app.report(app.second, .connected)
        app.go(to: app.second, .second)

        app.model.activePane = .second
        app.pressBadge()
        #expect(app.model.activePane == .first)
        #expect(app.menus.last?.items.map(\.title) == [disconnect, reconnect, terminal, copyURL])
        // Only a saved server has a URL here, and no window has a terminal.
        #expect(app.enabled == [disconnect: true, reconnect: false, terminal: false, copyURL: false])

        app.model.activePane = .second
        try app.choose(disconnect)
        #expect(app.model.activePane == .first)
        try await eventually { app.requests.values.contains(.disconnect(app.first.id)) }
        #expect(!app.requests.values.contains(.disconnect(app.second.id)))

        app.report(app.first, .disconnected(.requested))
        app.pressBadge()
        #expect(app.enabled == [disconnect: false, reconnect: true, terminal: false, copyURL: false])
        app.model.activePane = .second
        let before = app.requests.values.count
        try app.choose(reconnect)
        try await eventually { app.requests.values.count > before }
        #expect(app.requests.values.last == .connect(app.first, certificatePin: nil))
    }

    @Test("The rows are dimmed while reconnecting and offline, also in a new file view, and in no other state")
    func dimmed() async throws {
        let app = try await Servers()
        defer { app.close() }
        try await app.show(app.first)
        #expect(app.alpha == 1)

        app.report(app.first, .reconnecting(attempt: 1))
        try await eventually { app.alpha == 0.5 }
        app.model.pane(.first).currentTab.viewMode = .icons
        try await eventually { app.controller.fileViewController is IconViewController }
        #expect(app.alpha == 0.5)

        app.report(app.first, .connected)
        try await eventually { app.alpha == 1 }
        app.report(app.first, .disconnected(.failed(.connectionLost)))
        try await eventually { app.alpha == 0.5 }
        app.report(app.first, .disconnected(.requested))
        try await eventually { app.alpha == 1 }
        app.report(app.first, .disconnected(.failed(.hostKeyRejected)))
        try await eventually { app.badge.title == "Offline" }
        #expect(app.alpha == 1)
    }

    @Test(
        "A state of the whole pane lies over the columns too",
        arguments: [PaneState.notConnected, .connecting, .disconnected, .error(.hostKeyRejected), .offline])
    func overColumns(_ state: PaneState) async throws {
        let app = try await Servers()
        defer { app.close() }
        app.model.pane(.first).currentTab.viewMode = .columns
        switch state {
        case .notConnected: app.go(to: app.first)
        case .connecting:
            try await app.begin(app.first)
            app.go(to: app.first)
        // No row of any column has been read.
        case .offline:
            try await app.begin(app.first)
            app.go(to: app.first)
            // As `MainWindow.open` does: the pane itself does not connect.
            let tab = app.model.pane(.first).currentTab
            tab.shownVisit = tab.visit
            app.report(app.first, .disconnected(.failed(.connectionRefused)))
        case .disconnected:
            try await app.show(app.first)
            app.report(app.first, .disconnected(.requested))
        default:
            try await app.show(app.first)
            app.report(app.first, .disconnected(.failed(.hostKeyRejected)))
        }
        try await eventually { app.stateView != nil && app.chrome.asked.last == state }
        #expect(app.controller.fileViewController is ColumnViewController)

        if state != .connecting { try await app.begin(app.first) }
        app.report(app.first, .connected)
        try await eventually { app.stateView == nil }
    }

    @Test("Reconnecting, offline and the error of one folder lie over no columns")
    func columnsStayUsable() async throws {
        let app = try await Servers()
        defer { app.close() }
        app.model.pane(.first).currentTab.viewMode = .columns
        try await app.show(app.first)
        app.report(app.first, .reconnecting(attempt: 1))
        try await eventually { app.alpha == 0.5 }
        #expect(app.stateView == nil)
        app.report(app.first, .disconnected(.failed(.connectionLost)))
        try await eventually { app.badge.title == "Offline" }
        await updated()
        #expect(app.stateView == nil)

        app.report(app.first, .connected)
        app.model.pane(.first).currentTab.navigate(
            to: Location(fileSystem: .connection(app.first.id), path: path("missing")))
        try await eventually {
            if case .error = app.main.folder(.first).summary.state { true } else { false }
        }
        await updated()
        #expect(app.stateView == nil)
    }
}
