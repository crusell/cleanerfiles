import AppKit
import ConnectionStore
import EngineProtocol
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The first pane of a window on a saved connection, with the states of the engine set by the test.
@MainActor private struct Remote {
    let fixture: ConnectionsFixture
    let spec: ConnectionSpec
    let folder: PaneFolder
    var states: ConnectionStates { fixture.coordinator.connections }

    init(_ spec: ConnectionSpec? = nil, isSaved: Bool = true) async throws {
        fixture = try await ConnectionsFixture()
        var server = ConnectionSpec(protocol: .sftp, host: "web01.example.com")
        server.name = "web01"
        self.spec = spec ?? server
        if isSaved {
            let library = try #require(await fixture.list.library.value)
            try await library.save(self.spec)
        }
        folder = fixture.window.folders.first
        folder.tab.navigate(
            to: Location(fileSystem: .connection(self.spec.id), path: try VFSPath.root.appending("remote")))
        // The pane itself does not connect.
        folder.tab.shownVisit = folder.tab.visit
        if isSaved {
            let remote = try #require(fixture.window.remote)
            try await wait("The connection") { !remote.saved.isEmpty }
        }
    }

    func panel(_ state: PaneState) throws -> NSWindow {
        let controller = try #require(PaneChrome().stateView(for: state, in: folder))
        controller.view.frame.size = NSSize(width: 500, height: 400)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 500, height: 400), styleMask: .titled,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 500, height: 400))
        return window
    }

    var connects: Int { fixture.engine.requests.count { if case .connect = $0 { true } else { false } } }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PaneStateViews {
    private func expect(_ window: NSWindow, _ text: String) async throws {
        try await wait("\(text)") { window.elements.texts.contains { $0.contains(text) } }
    }

    @Test(
        "Not connected says why, has Connect and the hint",
        arguments: [PaneState.notConnected, .disconnected])
    func notConnected(state: PaneState) async throws {
        let remote = try await Remote()
        let window = try remote.panel(state)
        try await expect(window, "Not Connected")
        try await expect(window, "web01")
        #expect(window.elements.hasButton("Connect"))
        try await expect(window, "⌘K")
        try window.elements.press(button: "Connect")
        try await wait("A connect") { remote.connects == 1 }
    }

    @Test("Why it is not connected: since the start, by the user, after idling, cancelled")
    func reasons() {
        let reasons: [ConnectionState?] = [
            nil, .disconnected(.requested), .disconnected(.idle), .disconnected(.failed(.cancelled)),
        ]
        let texts = reasons.map { ConnectionStateView.reason($0, server: "web01") }
        #expect(Set(texts).count == 4)
        for text in texts { #expect(text.contains("web01") && !text.hasPrefix("state.")) }
        #expect(ConnectionStateView.reason(nil, server: nil) != texts[0])
    }

    @Test("A server that cannot be reached at the first connect has a view too")
    func offline() async throws {
        let remote = try await Remote()
        remote.states.add(remote.spec.id)
        #expect(remote.states.change(remote.spec.id, to: .disconnected(.failed(.hostNotFound("web01")))))
        let window = try remote.panel(.offline)
        try await expect(window, "Not Connected")
        try window.elements.press(button: "Connect")
        try await wait("A connect") { remote.connects == 1 }
    }

    @Test("A connection that is not saved has no Connect")
    func notSaved() async throws {
        let remote = try await Remote(isSaved: false)
        let window = try remote.panel(.notConnected)
        try await expect(window, "Not Connected")
        try await expect(window, "not saved")
        #expect(!window.elements.hasButton("Connect"))
    }

    @Test("Connecting has a spinner, the name and Cancel, which ends the connection")
    func connecting() async throws {
        let remote = try await Remote()
        remote.states.add(remote.spec.id)
        let window = try remote.panel(.connecting)
        try await expect(window, "Connecting to \u{2068}web01\u{2069}…")
        try window.elements.press(button: "Cancel")
        try await wait("A disconnect") {
            remote.fixture.engine.requests.contains(.disconnect(remote.spec.id))
        }
    }

    @Test(
        "An error of the connection is said in plain words, without what the server says",
        arguments: [
            (VFSError.authenticationFailed(reason: "SERVER"), "did not accept the sign-in"),
            (.hostKeyRejected, "key of the server"),
            (.certificateRejected(reason: "SERVER"), "certificate of the server"),
            (.unsupported(operation: "SERVER"), "cannot open this kind of connection yet"),
        ])
    func errors(error: VFSError, text: String) async throws {
        let remote = try await Remote()
        remote.states.add(remote.spec.id)
        #expect(remote.states.change(remote.spec.id, to: .disconnected(.failed(error))))
        #expect(remote.folder.connectionState?.paneState == .error(error))
        let window = try remote.panel(.error(error))
        try await expect(window, text)
        #expect(!window.elements.texts.contains { $0.contains("SERVER") })
        #expect(window.elements.hasButton("Try Again") && window.elements.hasButton("Go Back"))
        let before = remote.connects
        try window.elements.press(button: "Try Again")
        try await wait("It reconnects") { remote.connects == before + 1 }
    }
}
