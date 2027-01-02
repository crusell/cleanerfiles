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
    private(set) var finds = 0
    func find() { finds += 1 }
    var onPrompt: (@MainActor (Bool) -> Void)?
    func enter(_ line: [UInt8]) -> Bool { false }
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

    @Test("The terminal gets the keys without ⌘, ⌘K clears it and ⌘F searches it, only while it has the focus")
    func keys() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        test.window.perform(.openTerminalHere)
        let screen = try #require(test.screens.first)
        try await wait("The focus") { test.panel.firstResponder === screen.view }
        test.panel.press("r", keyCode: 15, modifiers: .control)
        test.panel.press("`", keyCode: 50, modifiers: .control)
        test.panel.press("c", keyCode: 8, modifiers: .command)
        test.panel.press("k", keyCode: 40, modifiers: .command)
        test.panel.press("f", keyCode: 3, modifiers: .command)
        #expect(screen.typed == ["r"] && screen.clears == 1 && screen.finds == 1)
        // The same key on a Russian keyboard.
        test.panel.press("\u{43B}", keyCode: 40, modifiers: .command)
        #expect(screen.clears == 2)
        test.panel.makeFirstResponder(nil)
        test.panel.press("r", keyCode: 15, modifiers: .control)
        test.panel.press("k", keyCode: 40, modifiers: .command)
        test.panel.press("f", keyCode: 3, modifiers: .command)
        #expect(screen.typed.count == 1 && screen.clears == 2 && screen.finds == 1)
    }

    @Test("⌃⇥ and ⌃⇧⇥ change between the sessions, and the keyboard goes along")
    func sessionKeys() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        for count in 1...2 {
            test.window.perform(.openTerminalHere)
            try await wait("The focus") {
                test.screens.count == count && test.panel.firstResponder === test.screens.last?.view
            }
        }
        for (modifiers, index) in [(NSEvent.ModifierFlags.control, 0), (.control, 1), ([.control, .shift], 0)] {
            test.panel.press("\t", keyCode: 48, modifiers: modifiers)
            try await wait("Session \(index)") { test.panel.firstResponder === test.screens[index].view }
        }
        #expect(test.screens.flatMap(\.typed) == [])
    }

    @Test("Follow active pane can be switched on once the shell has reported a prompt")
    func follow() async throws {
        let test = try await Panel(server())
        defer { test.panel.close() }
        test.window.perform(.openTerminalHere)
        try await test.shows("Follow active pane")
        try await wait("The start") { test.window.terminal?.state == .running }
        let session = try #require(test.window.terminal)
        func press() throws {
            let box = test.panel.elements.first { $0.role == .checkBox && $0.texts.contains("Follow active pane") }
            try #require(box).press()
        }
        try press()
        #expect(!session.followsPane)
        test.screens[0].onPrompt?(true)
        #expect(session.hasShellIntegration)
        try await Task.sleep(for: .milliseconds(50))
        try press()
        #expect(session.followsPane)
    }

    @Test("The question before a paste names the number of lines, and Return pastes")
    func pastePrompt() {
        let alert = PastePrompt.makeAlert(for: "one\r\ntwo\nthree")
        #expect(alert.messageText == "Paste 3 lines into the terminal?")
        #expect(alert.buttons.map(\.title) == ["Paste", "Cancel"] && alert.buttons[0].keyEquivalent == "\r")
        #expect(!alert.informativeText.hasPrefix("terminal."))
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
