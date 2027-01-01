import AppKit
import EngineProtocol
import Foundation
import PaneUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The banner of the first pane, placed as `PaneViewController` places it, in a window that is never ordered in.
@MainActor private final class Placed {
    let controller: NSViewController
    let window: NSWindow
    let fileView = NSView()
    private let stack: NSStackView

    init(_ controller: NSViewController, width: CGFloat = 500) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        self.controller = controller
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        stack = NSStackView(views: [fileView])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: 400), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        stack.insertArrangedSubview(controller.view, at: 0)
        controller.view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            fileView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            controller.view.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        AccessibleElement.startAssistiveApp()
    }

    var height: CGFloat {
        window.layoutIfNeeded()
        return controller.view.frame.height
    }

    /// Nothing to see and nothing to hear.
    var isAbsent: Bool {
        height == 0 && controller.view.fittingSize.height == 0 && fileView.frame.height == 400 && elements.isEmpty
    }

    /// What the pane exposes for the banner. The view of the files has nothing.
    var elements: [AccessibleElement] { AccessibleElement.all(in: stack.accessibilityChildren() ?? []) }
    var texts: [String] { elements.texts }
    var hasReview: Bool { elements.hasButton("Review") }
    func pressReview() throws { try elements.press(button: "Review") }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PromptBanner {
    private func folder(of fixture: PromptFixture, on fileSystem: FileSystemID? = nil) throws -> PaneFolder {
        let folder = fixture.window.folders.first
        folder.tab.navigate(
            to: Location(
                fileSystem: fileSystem ?? .connection(fixture.spec.id), path: try VFSPath.root.appending("remote")))
        return folder
    }

    private func place(_ fixture: PromptFixture, width: CGFloat = 500) throws -> Placed {
        let folder = try folder(of: fixture)
        let chrome = PaneChrome(coordinator: fixture.coordinator)
        return Placed(try #require(chrome.banner(for: .content, in: folder, current: nil)), width: width)
    }

    private func content(_ fixture: PromptFixture) -> PromptBannerContent {
        PromptBannerContent(fixture.spec.id, coordinator: fixture.coordinator)
    }

    private func expectBanner(_ fixture: PromptFixture, _ placed: Placed, _ what: Comment) async throws {
        try await wait(what) { placed.height > 0 && !placed.texts.isEmpty }
    }

    @Test("The banner stays while the pane is on the same connection")
    func sameBanner() async throws {
        let fixture = await PromptFixture()
        let chrome = PaneChrome(coordinator: fixture.coordinator)
        let remote = try folder(of: fixture)
        let banner = try #require(chrome.banner(for: .loading, in: remote, current: nil))
        #expect(chrome.banner(for: .content, in: remote, current: banner) === banner)
        let other = try folder(of: fixture, on: .connection(ConnectionID()))
        #expect(chrome.banner(for: .content, in: other, current: banner) !== banner)
    }

    @Test("A local folder and a window without a coordinator have no banner; an archive on a server has one")
    func folders() async throws {
        let fixture = await PromptFixture()
        let chrome = PaneChrome(coordinator: fixture.coordinator)
        #expect(chrome.banner(for: .content, in: fixture.window.folders.first, current: nil) == nil)
        let remote = try folder(of: fixture)
        #expect(chrome.banner(for: .content, in: remote, current: nil) != nil)
        #expect(chrome.banner(for: .loading, in: remote, current: nil) != nil)
        #expect(PaneChrome().banner(for: .content, in: remote, current: nil) == nil)
        let file = Location(fileSystem: .connection(fixture.spec.id), path: try VFSPath.root.appending("a.zip"))
        #expect(
            chrome.banner(for: .content, in: try folder(of: fixture, on: .archive(container: file)), current: nil)
                != nil)
    }

    @Test("Without anything to say it has no height and no element, and the same controller grows and shrinks")
    func size() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await fixture.settle()
        #expect(placed.isAbsent, "A connection that nobody knows")
        try await fixture.connect(from: .background)
        try await fixture.settle()
        #expect(placed.isAbsent)

        let decision = fixture.askHostKey()
        try await expectBanner(fixture, placed, "It needs attention")
        #expect(placed.hasReview)
        #expect(placed.fileView.frame.height == 400 - placed.height)
        #expect(placed.texts.contains { $0.contains("web01.example.com") && $0.contains("needs your attention") })
        #expect(!placed.window.isVisible && fixture.screen.begun == 0)

        try placed.pressReview()
        try await wait("The sheet") { fixture.screen.sheet != nil }
        try await wait("Gone during the sheet") { placed.isAbsent }
        try await fixture.passGuard { try fixture.screen.pressReturn() }
        #expect(await decision.value == .trust)
        try await fixture.settle()
        #expect(placed.isAbsent)
    }

    @Test("In the pane itself the banner opens above the files and closes again")
    func inPane() async throws {
        let fixture = await PromptFixture()
        let pane = PaneViewController(
            folder: try folder(of: fixture), chrome: PaneChrome(coordinator: fixture.coordinator))
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 500, height: 400), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        pane.view.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        pane.view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(pane.view)
        func banner() -> PromptBannerController? {
            window.layoutIfNeeded()
            return pane.children.lazy.compactMap { $0 as? PromptBannerController }.first
        }
        try await fixture.connect(from: .background)
        try await wait("The pane asks for its banner") { banner() != nil }
        try await fixture.settle()
        #expect(banner()?.view.frame.height == 0)
        let first = banner()
        let decision = fixture.askHostKey()
        try await wait("It opens") { (banner()?.view.frame.height ?? 0) > 0 }
        #expect(banner() === first && first?.view.frame.width == 500 && pane.view.frame.height == 400)
        decision.cancel()
        _ = await decision.value
        fixture.report(.connecting)
        try await wait("It closes") { banner()?.view.frame.height == 0 }
        #expect(!window.isVisible)
    }

    @Test("After the limit the banner stays, and Review connects again from this window")
    func reviewAfterLimit() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await fixture.connect(from: .background)
        let decision = fixture.askHostKey()
        try await expectBanner(fixture, placed, "It needs attention")
        await fixture.passLimit()
        #expect(await decision.value == .cancel)
        fixture.report(.disconnected(.failed(.hostKeyRejected)))
        try await fixture.settle()
        #expect(placed.hasReview && fixture.connects == 1)
        try placed.pressReview()
        try await wait("A new connect") { fixture.connects == 2 }
        try await wait("No banner") { placed.isAbsent }
        let next = fixture.askHostKey()
        try await wait("Its question comes to the window") { fixture.screen.sheet != nil }
        next.cancel()
        #expect(await next.value == .cancel)
    }

    @Test("A question that was lost is told until the next attempt")
    func lostQuestion() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await fixture.connect(from: .window(fixture.window.model.id))
        let decision = fixture.askHostKey()
        try await wait("A sheet") { fixture.screen.sheet != nil }
        #expect(placed.isAbsent)
        decision.cancel()
        #expect(await decision.value == .cancel)
        try await expectBanner(fixture, placed, "It says so")
        #expect(placed.texts.contains("The connection was lost before you answered.") && !placed.hasReview)
        fixture.report(.disconnected(.failed(.connectionLost)))
        #expect(content(fixture).rows.map(\.kind) == [.offline, .lostQuestion])
        try await fixture.connect(from: .window(fixture.window.model.id))
        try await wait("Gone") { placed.isAbsent }
    }

    @Test("The text of a notice is quoted, on one line and without control characters")
    func notice() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await fixture.connect(from: .window(fixture.window.model.id))
        #expect(
            fixture.connections.show(
                ConnectionNotice(
                    connection: fixture.spec.id,
                    text: "Touch\u{202E} your\nkey" + String(repeating: "x", count: 10_000))))
        let row = try #require(content(fixture).rows.first)
        #expect(row.kind == .notice && content(fixture).rows.count == 1)
        #expect(row.text.hasPrefix("Message from the connection: “\u{2068}Touch\\u{202E} your\\u{0A}key"))
        #expect(row.text.hasSuffix("\u{2069}”") && row.text.utf8.count < 600)
        try await expectBanner(fixture, placed, "The notice")
        #expect(placed.height < 120, "At most four lines")
        fixture.report(.connected)
        try await wait("Gone with the next state") { placed.isAbsent }
    }

    @Test("A key that was not saved has a text of the app, which wraps in a narrow pane")
    func hostKeyNotSaved() async throws {
        let fixture = await PromptFixture()
        let (wide, narrow) = (try place(fixture, width: 1_200), try place(fixture, width: 260))
        try await fixture.connect(from: .window(fixture.window.model.id))
        fixture.report(.connected)
        #expect(
            fixture.connections.show(
                ConnectionNotice(
                    connection: fixture.spec.id, kind: .hostKeyNotSaved(host: "a\u{202E}b.example.com", port: 2222))))
        let row = try #require(content(fixture).rows.first)
        #expect(row.kind == .keyNotSaved)
        #expect(row.text.contains("could not be saved") && row.text.contains("2222"))
        #expect(row.text.contains("a\\u{202E}b.example.com") && !row.text.contains("\u{202E}"))
        try await expectBanner(fixture, wide, "The wide one")
        try await wait("The narrow one has more lines") { narrow.height > wide.height + 20 }
        #expect(narrow.window.frame.width == 260 && narrow.controller.view.frame.width == 260)
    }

    @Test("What needs the user comes first, and the toolbar item has its dot meanwhile")
    func order() async throws {
        let fixture = await PromptFixture()
        try await fixture.connect(from: .background)
        #expect(content(fixture).rows.isEmpty)
        let decision = fixture.askHostKey()
        try await wait("Attention") { fixture.coordinator.needsAttention }
        #expect(fixture.connections.show(ConnectionNotice(connection: fixture.spec.id, text: "Hello")))
        #expect(content(fixture).rows.map(\.kind) == [.attention, .notice])
        func item() -> TransfersToolbarContent {
            TransfersToolbarItem(window: fixture.window.model, coordinator: fixture.coordinator)
                .content(of: fixture.transfers)
        }
        #expect(item().showsDot && item().value.contains("a connection needs your attention"))
        decision.cancel()
        _ = await decision.value
        // The fixture has a transfer that waits for a decision, so the dot itself stays.
        #expect(!item().value.contains("connection"))
    }

    // MARK: - The state of the connection

    private func connected(_ fixture: PromptFixture) async throws {
        try await fixture.connect(from: .window(fixture.window.model.id))
        fixture.report(.connected)
    }

    @Test(
        "Reconnecting, a restarted engine and a lost connection are told in one row with its buttons",
        arguments: [
            (ConnectionState.reconnecting(attempt: 2), "Attempt 2", ["Retry Now", "Disconnect"]),
            (.disconnected(.engineRestarted), "was restarted", ["Reconnect"]),
            (.disconnected(.failed(.connectionLost)), "is offline", ["Reconnect", "Show Transfers"]),
        ])
    func connectionStates(state: ConnectionState, text: String, buttons: [String]) async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await connected(fixture)
        try await fixture.settle()
        #expect(placed.isAbsent)
        fixture.report(state)
        try await expectBanner(fixture, placed, "It follows by itself")
        let row = try #require(content(fixture).rows.first)
        #expect(content(fixture).rows.count == 1 && row.text.contains(text))
        #expect(row.text.contains("web01.example.com") || row.kind == .engineRestarted)
        for button in buttons { #expect(placed.elements.hasButton(button), "\(button)") }
        fixture.report(.connected)
        try await wait("Gone") { placed.isAbsent }
    }

    @Test(
        "Each reason of Offline has its own plain sentence",
        arguments: [[VFSError.connectionLost, .timedOut, .serverBusy(), .hostNotFound("x"), .connectionRefused]])
    func offlineReasons(errors: [VFSError]) async throws {
        let fixture = await PromptFixture()
        try await connected(fixture)
        let texts = errors.map { error in
            fixture.report(.disconnected(.failed(error)))
            return content(fixture).rows.first?.text ?? ""
        }
        #expect(Set(texts).count == errors.count && !texts.contains(""))
    }

    @Test("A state with a centred view has no row")
    func centredStates() async throws {
        let fixture = await PromptFixture()
        try await connected(fixture)
        for reason in [
            DisconnectReason.requested, .idle, .failed(.cancelled), .failed(.hostKeyRejected),
        ] {
            fixture.report(.disconnected(reason))
            #expect(content(fixture).rows.isEmpty, "\(reason)")
        }
        fixture.report(.connecting)
        #expect(content(fixture).rows.isEmpty)
    }

    @Test("Retry Now connects, and Disconnect ends the attempts")
    func retryAndDisconnect() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await connected(fixture)
        fixture.report(.reconnecting(attempt: 1))
        try await expectBanner(fixture, placed, "Reconnecting")
        try placed.elements.press(button: "Disconnect")
        try await wait("A disconnect") { fixture.engine.requests.contains(.disconnect(fixture.spec.id)) }
        fixture.report(.disconnected(.failed(.connectionLost)))
        try await wait("Offline") { placed.elements.hasButton("Reconnect") }
        try placed.elements.press(button: "Show Transfers")
        #expect(fixture.window.model.bottomPanel.tab == .transfers)
        // Last, because connecting takes the row away.
        let before = fixture.connects
        try placed.elements.press(button: "Reconnect")
        try await wait("A connect") { fixture.connects == before + 1 }
    }

    @Test("After the engine has stopped, Try Again allows the relaunch")
    func stopped() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await connected(fixture)
        // The pane connects when it first shows a server that is not open, which would count as well.
        let tab = fixture.window.folders.first.tab
        try await wait("The pane shows the folder") { tab.shownVisit == tab.visit }
        fixture.coordinator.allowRelaunch = { [engine = fixture.engine.engine, connections = fixture.connections] in
            engine.allowRelaunch()
            Task { @MainActor in connections.engineChanged(to: .idle) }
        }
        fixture.connections.engineChanged(to: .stopped)
        fixture.report(.disconnected(.engineRestarted))
        try await expectBanner(fixture, placed, "Stopped")
        #expect(content(fixture).rows.map(\.kind) == [.stopped])
        try placed.elements.press(button: "Try Again")
        try await wait("The relaunch") { fixture.engine.relaunches == 1 }
    }

    @Test("The Transfers popover names a connection that needs attention and offers Review")
    func popover() async throws {
        let fixture = await PromptFixture()
        try await fixture.connect(from: .background)
        let decision = fixture.askHostKey()
        try await wait("Attention") { fixture.coordinator.needsAttention }
        let item = TransfersToolbarItem(window: fixture.window.model, coordinator: fixture.coordinator)
        #expect(item.attention.map(\.id) == [fixture.spec.id])
        let popover = NSWindow.neverShown(
            TransfersPopover(
                transfers: fixture.transfers, attention: item.attention, review: item.review, showAll: {}))
        #expect(popover.elements.texts.contains { $0.contains("web01.example.com") })
        try popover.elements.press(button: "Review")
        try await wait("The sheet") { fixture.screen.sheet != nil }
        decision.cancel()
        _ = await decision.value
    }
}
