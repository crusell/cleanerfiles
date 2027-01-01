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
        // SwiftUI makes its elements only when an assistive app asks for them, so the test process asks itself.
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
    }

    var height: CGFloat {
        window.layoutIfNeeded()
        return controller.view.frame.height
    }

    /// Nothing to see and nothing to hear.
    var isAbsent: Bool {
        height == 0 && controller.view.fittingSize.height == 0 && fileView.frame.height == 400 && elements.isEmpty
    }

    private static func value(_ name: String, of element: NSObject) -> Any? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    /// Every element that the pane exposes for the banner, with its texts. The view of the files has none.
    private var elements: [(object: NSObject, texts: [String])] {
        func collect(_ object: Any) -> [(object: NSObject, texts: [String])] {
            guard let element = object as? NSObject else { return [] }
            let texts = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"]
                .compactMap { Self.value($0, of: element) as? String }
            return [(element, texts)]
                + (Self.value("accessibilityChildren", of: element) as? [Any] ?? []).flatMap(collect)
        }
        return (stack.accessibilityChildren() ?? []).flatMap(collect)
    }

    var texts: [String] { elements.flatMap(\.texts) }

    private var review: NSObject? {
        elements.first {
            Self.value("accessibilityRole", of: $0.object) as? String == NSAccessibility.Role.button.rawValue
                && $0.texts.contains("Review")
        }?.object
    }

    var hasReview: Bool { review != nil }

    func pressReview() throws {
        _ = try #require(review, "No Review button").perform(NSSelectorFromString("accessibilityPerformPress"))
    }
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
        return Placed(try #require(chrome.banner(for: .content, in: folder)), width: width)
    }

    private func content(_ fixture: PromptFixture) -> PromptBannerContent {
        PromptBannerContent(fixture.spec.id, coordinator: fixture.coordinator)
    }

    private func expectBanner(_ fixture: PromptFixture, _ placed: Placed, _ what: Comment) async throws {
        try await fixture.wait(what) { placed.height > 0 && !placed.texts.isEmpty }
    }

    @Test("A local folder and a window without a coordinator have no banner; an archive on a server has one")
    func folders() async throws {
        let fixture = await PromptFixture()
        let chrome = PaneChrome(coordinator: fixture.coordinator)
        #expect(chrome.banner(for: .content, in: fixture.window.folders.first) == nil)
        let remote = try folder(of: fixture)
        #expect(chrome.banner(for: .content, in: remote) != nil)
        #expect(chrome.banner(for: .loading, in: remote) != nil)
        #expect(PaneChrome().banner(for: .content, in: remote) == nil)
        let file = Location(fileSystem: .connection(fixture.spec.id), path: try VFSPath.root.appending("a.zip"))
        #expect(chrome.banner(for: .content, in: try folder(of: fixture, on: .archive(container: file))) != nil)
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
        try await fixture.wait("The sheet") { fixture.screen.sheet != nil }
        try await fixture.wait("Gone during the sheet") { placed.isAbsent }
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
        try await fixture.wait("The pane asks for its banner") { banner() != nil }
        try await fixture.settle()
        #expect(banner()?.view.frame.height == 0)
        let first = banner()
        let decision = fixture.askHostKey()
        try await fixture.wait("It opens") { (banner()?.view.frame.height ?? 0) > 0 }
        #expect(banner() === first && first?.view.frame.width == 500 && pane.view.frame.height == 400)
        decision.cancel()
        _ = await decision.value
        fixture.report(.connecting)
        try await fixture.wait("It closes") { banner()?.view.frame.height == 0 }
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
        try await fixture.wait("A new connect") { fixture.connects == 2 }
        try await fixture.wait("No banner") { placed.isAbsent }
        let next = fixture.askHostKey()
        try await fixture.wait("Its question comes to the window") { fixture.screen.sheet != nil }
        next.cancel()
        #expect(await next.value == .cancel)
    }

    @Test("A question that was lost is told until the next attempt")
    func lostQuestion() async throws {
        let fixture = await PromptFixture()
        let placed = try place(fixture)
        try await fixture.connect(from: .window(fixture.window.model.id))
        let decision = fixture.askHostKey()
        try await fixture.wait("A sheet") { fixture.screen.sheet != nil }
        #expect(placed.isAbsent)
        decision.cancel()
        #expect(await decision.value == .cancel)
        try await expectBanner(fixture, placed, "It says so")
        #expect(placed.texts.contains("The connection was lost before you answered.") && !placed.hasReview)
        fixture.report(.disconnected(.failed(.connectionLost)))
        #expect(content(fixture).rows.map(\.kind) == [.lostQuestion])
        try await fixture.connect(from: .window(fixture.window.model.id))
        try await fixture.wait("Gone") { placed.isAbsent }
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
        try await fixture.wait("Gone with the next state") { placed.isAbsent }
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
        try await fixture.wait("The narrow one has more lines") { narrow.height > wide.height + 20 }
        #expect(narrow.window.frame.width == 260 && narrow.controller.view.frame.width == 260)
    }

    @Test("What needs the user comes first, and the toolbar item has its dot meanwhile")
    func order() async throws {
        let fixture = await PromptFixture()
        try await fixture.connect(from: .background)
        #expect(content(fixture).rows.isEmpty)
        let decision = fixture.askHostKey()
        try await fixture.wait("Attention") { fixture.coordinator.needsAttention }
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
}
