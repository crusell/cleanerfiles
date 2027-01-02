import AppKit
import ConnectionStore
import EngineProtocol
import SwiftUI
import TerminalUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A screen with a view that only takes the keyboard.
@MainActor private final class FakeScreen: TerminalHosting {
    private final class Field: NSView {
        var onFocusChange: (@MainActor (Bool) -> Void)?
        var typed: [String] = []
        override func keyDown(with event: NSEvent) { typed.append(event.charactersIgnoringModifiers ?? "") }
        override var acceptsFirstResponder: Bool { true }
        override func becomeFirstResponder() -> Bool {
            onFocusChange?(true)
            return true
        }
        override func resignFirstResponder() -> Bool {
            onFocusChange?(false)
            return true
        }
    }

    private let field = Field()
    private var onEnd: (@MainActor (Int32) -> Void)?
    var view: NSView { field }
    var onFocusChange: (@MainActor (Bool) -> Void)? {
        get { field.onFocusChange }
        set { field.onFocusChange = newValue }
    }
    func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) { self.onEnd = onEnd }
    func end() {}
    private(set) var clears = 0
    func clearScrollback() { clears += 1 }
    var typed: [String] { field.typed }
    func exit(_ status: Int32) { onEnd?(status) }
}

/// The panel of a window whose first pane is on a connected server, in an NSWindow that never shows.
@MainActor private final class Panel {
    let fixture: ConnectionsFixture
    let panel: NSWindow
    private(set) var screens: [FakeScreen] = []
    var window: WindowModel { fixture.window.model }

    init(_ spec: ConnectionSpec) async throws {
        fixture = try await ConnectionsFixture()
        fixture.engine.answer = {
            if case .openTerminalInfo = $0 { .terminalInfo(TerminalInfo(arguments: ["ssh"])) } else { .done }
        }
        try await #require(await fixture.list.library.value).save(spec)
        let remote = try #require(fixture.window.remote)
        try await wait("The connection") { !remote.saved.isEmpty }
        panel = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1000, height: 300), styleMask: .titled,
            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        window.terminals = TerminalSessionModel(remote: remote) { [unowned self] in
            screens.append(FakeScreen())
            return screens.last!
        }
        remote.states.add(spec.id)
        _ = remote.states.change(spec.id, to: .connected)
        let tab = window.pane(.first).currentTab
        tab.navigate(to: Location(fileSystem: .connection(spec.id), path: try VFSPath.root.appending("remote")))
        NSApplication.shared.setActivationPolicy(.prohibited)
        let transfers = await FakeEngine().model([])
        panel.contentViewController = NSHostingController(
            rootView: BottomPanelView(model: TransfersPanelModel(window: fixture.window, transfers: transfers)))
        panel.setContentSize(NSSize(width: 1000, height: 300))
    }

    func shows(_ text: String) async throws {
        try await wait("\(text)") { panel.elements.texts.contains { $0.contains(text) } }
    }

    func isGone(_ text: String) async throws {
        try await wait("Not \(text)") { !panel.elements.texts.contains { $0.contains(text) } }
    }
}

private func server(_ proto: ConnectionProtocol = .sftp) -> ConnectionSpec {
    var spec = ConnectionSpec(name: "web01", protocol: proto, host: "web01.example.com")
    if proto == .sftp { spec.user = "demo" }
    return spec
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_TerminalPanel {
    @Test("The panel shows the session, gives it the keyboard, and says when it has ended; Reconnect opens another")
    func session() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        test.window.perform(.openTerminalHere)
        try await test.shows("demo@web01.example.com")
        try await test.shows("/remote")
        let screen = try #require(test.screens.first)
        try await wait("The focus") { test.panel.firstResponder === screen.view }
        #expect(test.window.bottomPanelHasFocus)
        try await wait("The end of opening") { test.window.terminal?.state == .running }
        #expect(!test.panel.elements.hasButton("Reconnect"))

        screen.exit(0)
        try await test.shows("The session has ended.")
        #expect(screen.view.window === test.panel, "What it printed stays")
        try test.panel.elements.press(button: "Reconnect")
        try await wait("The new one") { test.screens.count == 2 && test.screens[1].view.window === test.panel }
        try await test.isGone("The session has ended.")
        #expect(screen.view.window == nil && test.window.terminals?.sessions.count == 2)
        try await wait("The focus") { test.panel.firstResponder === test.screens[1].view }

        try test.panel.elements.press(button: "Close Terminal Session")
        try await test.shows("The session has ended.")
        #expect(screen.view.window === test.panel)
    }

    @Test("The tabs change between the transfers and the terminal, which keeps its screen and gets the keyboard back")
    func tabs() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        test.window.perform(.openTerminalHere)
        let screen = try #require(test.screens.first)
        try await wait("The focus") { test.panel.firstResponder === screen.view }
        test.window.perform(.showTransfers)
        try await wait("The table") { test.panel.firstResponder is NSTableView }
        #expect(screen.view.window == nil && test.window.bottomPanelHasFocus)
        test.window.perform(.showTerminal)
        try await wait("The focus again") { test.panel.firstResponder === screen.view }
        #expect(test.screens.count == 1 && test.window.bottomPanelHasFocus)
    }

    @Test("The terminal gets every key without ⌘ but Show Terminal's, and ⌘K clears it, only while it has the focus")
    func keys() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        test.window.perform(.openTerminalHere)
        let screen = try #require(test.screens.first)
        try await wait("The focus") { test.panel.firstResponder === screen.view }
        test.panel.press("\t", keyCode: 48, modifiers: .control)
        test.panel.press("r", keyCode: 15, modifiers: .control)
        test.panel.press("`", keyCode: 50, modifiers: .control)
        test.panel.press("c", keyCode: 8, modifiers: .command)
        test.panel.press("k", keyCode: 40, modifiers: .command)
        #expect(screen.typed == ["\t", "r"] && screen.clears == 1)
        // The same key on a Russian keyboard.
        test.panel.press("\u{43B}", keyCode: 40, modifiers: .command)
        #expect(screen.clears == 2)
        test.panel.makeFirstResponder(nil)
        test.panel.press("r", keyCode: 15, modifiers: .control)
        test.panel.press("k", keyCode: 40, modifiers: .command)
        #expect(screen.typed.count == 2 && screen.clears == 2)
    }

    @Test("Without a session the panel says what to do, or that the server has no shell", arguments: [true, false])
    func empty(hasShell: Bool) async throws {
        let test = try await Panel(server(hasShell ? .sftp : .ftp))
        defer { test.panel.close() }
        test.window.bottomPanel.tab = .terminal
        try await test.shows(hasShell ? "No Terminal Session" : "No Terminal for “\u{2068}web01\u{2069}”")
        try await test.shows(hasShell ? "Open Terminal Here" : "S3, WebDAV and FTP servers")
        #expect(!test.panel.elements.hasButton("Close Terminal Session"))
    }
}
