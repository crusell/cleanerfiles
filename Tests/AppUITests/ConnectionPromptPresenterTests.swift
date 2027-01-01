import AppKit
import Credentials
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ConnectionPromptPresenter {
    /// Holds every `connect` until the test answers it or the app disconnects.
    @MainActor private final class Engine {
        private(set) var requests: [Request] = []
        private var connect: CheckedContinuation<Reply, any Error>?

        var connects: [ConnectionSpec] {
            requests.compactMap { if case .connect(let spec, _) = $0 { spec } else { nil } }
        }

        func send(_ request: Request) async throws -> Reply {
            requests.append(request)
            switch request {
            case .connect: return try await withCheckedThrowingContinuation { connect = $0 }
            case .stat:
                return .entry(
                    Entry(
                        name: FileName(raw: Data("folder".utf8)), kind: .directory, isHidden: false,
                        backendSpecific: [:]))
            case .disconnect:
                endConnect(with: .failure(VFSError.cancelled))
                return .done
            default: return .done
            }
        }

        func endConnect(with result: Result<Reply, any Error>) { connect.take()?.resume(with: result) }
    }

    /// The Connections window with a test that runs in it.
    @MainActor private final class Fixture {
        let engine = Engine()
        let screen = PromptScreen()
        let connections = ConnectionStates()
        let keychain = InMemoryKeychain()
        let prompts = PromptQueue(clock: ManualClock())
        let coordinator: PromptCoordinator
        /// Of the limit of the test.
        let clock = ManualClock()
        let test: ConnectionTestModel
        let presenter: PromptSheetPresenter
        /// The connection of the running test.
        private(set) var tested = ConnectionID()

        init() {
            coordinator = PromptCoordinator(
                prompts: prompts, connections: connections, credentials: CredentialStore(keychain: keychain))
            coordinator.send = { [engine] in try await engine.send($0) }
            test = ConnectionTestModel(coordinator: coordinator, clock: clock)
            presenter = PromptSheetPresenter(source: .init(test), surroundings: screen.surroundings)
        }

        static func running(_ protocol: ConnectionProtocol = .sftp) async throws -> Fixture {
            let fixture = Fixture()
            try await fixture.start(`protocol`)
            return fixture
        }

        /// The engine is connecting.
        func start(_ protocol: ConnectionProtocol = .sftp) async throws {
            let count = engine.connects.count
            var spec = ConnectionSpec(protocol: `protocol`, host: "web01.example.com")
            spec.user = "demo"
            test.start(spec)
            try await wait("The connect of the test") { engine.connects.count > count }
            tested = engine.connects[count].id
            report(.connecting)
        }

        func report(_ state: ConnectionState) { _ = connections.change(tested, to: state) }

        func askHostKey(_ state: HostKeyState = .unknown, of connection: ConnectionID? = nil)
            -> Task<HostKeyDecision, Never>
        {
            coordinator.askHostKey(state, of: connection ?? tested)
        }

        /// nil: cancelled.
        func ask(_ kind: CredentialKind = .password) -> Task<String?, Never> {
            coordinator.ask(kind, of: tested)
        }

        func sheet() async throws -> NSPanel {
            try await wait("A sheet") { screen.sheet != nil }
            return try #require(screen.sheet)
        }

        /// The view follows the input guard a moment later, so this presses until the sheet takes it.
        func press(_ press: () throws -> Void, until isDone: () -> Bool) async throws {
            try await wait("The sheet takes the key") {
                if !isDone() { try? press() }
                return isDone()
            }
        }

        func passGuard() async {
            await screen.clock.waitForSleeper()
            screen.clock.advance(by: InputGuard.delay)
        }

        /// Lets what is under way happen, before something is expected not to have happened.
        func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }
    }

    private static let changed = HostKeyState.changed(
        TrustedHostKey(
            fingerprint: "SHA256:trusted", trustedAt: nil, file: "/home/x/known_hosts", line: 1, isReplaceable: true))

    /// Nothing typed is in the panel. Never in an expectation of its own, whose message would show the text.
    private func isEmptied(_ panel: NSPanel) -> Bool {
        let field = panel.secureField
        return (field?.stringValue.isEmpty ?? true) && (field?.currentEditor()?.string.isEmpty ?? true)
    }

    // MARK: - The answers

    @Test("A typed password reaches the engine, and nothing is stored")
    func password() async throws {
        let fixture = try await Fixture.running()
        let reply = fixture.ask()
        let sheet = try await fixture.sheet()
        try sheet.type("correct horse")
        try await fixture.press(sheet.pressReturn) { fixture.screen.ended == 1 }
        // Not in an expectation, whose message would show it.
        let isRight = await reply.value == "correct horse"
        #expect(isRight)
        #expect(isEmptied(sheet))
        #expect(fixture.test.state == .testing && fixture.screen.begun == 1)
        #expect(fixture.keychain.items.isEmpty)
    }

    @Test("The buttons of the host key sheet do nothing until the input guard opens, and then the answer is sent")
    func hostKey() async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        let decision = fixture.askHostKey()
        let sheet = try await fixture.sheet()
        await screen.clock.waitForSleeper()
        #expect(screen.clock.sleeps == [InputGuard.delay])
        screen.clock.advance(by: .milliseconds(749))
        try await fixture.settle()
        sheet.pressReturn()
        sheet.pressEscape()
        for title in ["Trust and Connect", "Connect Once", "Cancel", "Copy Fingerprint"] {
            try sheet.elements.press(button: title)
        }
        try await fixture.settle()
        #expect(screen.sheet === sheet && fixture.test.question != nil && screen.copied.isEmpty)
        screen.clock.advance(by: .milliseconds(1))
        try await fixture.press(sheet.pressReturn) { screen.ended == 1 }
        #expect(await decision.value == .trust)
    }

    @Test("A certificate question of the test shows in the window, behind the input guard, and its answer is sent")
    func certificate() async throws {
        // No protocol with a form asks yet (M5-T13).
        let fixture = try await Fixture.running(.ftpsExplicit)
        let screen = fixture.screen
        let certificate = CertificateSummary(
            subject: "web01.example.com", issuer: "Example CA", notBefore: .distantPast, notAfter: .distantFuture,
            sha256: Data(repeating: 7, count: 32))
        let request = CertificateRequest(
            connection: fixture.tested, host: "web01.example.com", port: 21, chain: [certificate],
            problem: .untrustedIssuer)
        for (title, expected) in [("Cancel", CertificateDecision.cancel), ("Continue", .accept)] {
            let ended = screen.ended
            let decision = Task.immediate { [coordinator = fixture.coordinator] in
                await coordinator.confirmCertificate(request)
            }
            let sheet = try await fixture.sheet()
            try sheet.elements.press(button: title)
            try await fixture.settle()
            #expect(screen.sheet === sheet, "The guard is closed")
            await fixture.passGuard()
            let press = { try sheet.elements.press(button: title) }
            try await fixture.press(press) { screen.ended > ended }
            #expect(await decision.value == expected)
        }
    }

    @Test("Escape cancels both kinds of question")
    func escape() async throws {
        let fixture = try await Fixture.running()
        let reply = fixture.ask()
        let first = try await fixture.sheet()
        try await fixture.press(first.pressEscape) { fixture.screen.ended == 1 }
        let isCancelled = await reply.value == nil
        #expect(isCancelled)

        let decision = fixture.askHostKey()
        let second = try await fixture.sheet()
        await fixture.passGuard()
        try await fixture.press(second.pressEscape) { fixture.screen.ended == 2 }
        #expect(await decision.value == .cancel)
    }

    // MARK: - When a sheet opens

    @Test("It waits while the window is hidden, has another sheet or is not key, and comes after a notification")
    func waiting() async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        screen.isShown = false
        let reply = fixture.ask()
        try await fixture.settle()
        #expect(screen.begun == 0, "The window is hidden")
        screen.isShown = true
        screen.hasOtherSheet = true
        screen.post(NSWindow.didDeminiaturizeNotification)
        try await fixture.settle()
        #expect(screen.begun == 0, "It has another sheet")
        screen.hasOtherSheet = false
        screen.key = screen.other
        screen.post(NSWindow.didEndSheetNotification)
        try await fixture.settle()
        #expect(screen.begun == 0, "Another window is key")
        screen.key = screen.parent
        screen.post(NSWindow.didBecomeKeyNotification)
        _ = try await fixture.sheet()

        screen.isShown = false
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        try await wait("Gone with its window") { screen.sheet == nil }
        screen.isShown = true
        screen.key = nil
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        _ = try await fixture.sheet()
        #expect(screen.begun == 2 && fixture.test.question != nil, "No window is key, and nothing was answered")
        reply.cancel()
        _ = await reply.value
    }

    @Test("A question of another connection and a file conflict open no sheet")
    func others() async throws {
        let fixture = try await Fixture.running()
        // In the window of the test, where only the connection tells them apart.
        let window = try #require(fixture.test.window)
        let other = ConnectionSpec(protocol: .sftp, host: "other.example.com")
        let connect = Task { [coordinator = fixture.coordinator] in
            try? await coordinator.connect(other, isSaved: false, origin: .window(window))
        }
        try await wait("The other connect") { fixture.engine.connects.count == 2 }
        _ = fixture.connections.change(other.id, to: .connecting)
        let decision = fixture.askHostKey(of: other.id)
        let entry = Entry(
            name: FileName(raw: Data("a.txt".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
        let conflict = Conflict(
            jobID: JobID(), itemID: 1, kind: .fileExists, source: entry, destination: entry, remaining: 0)
        fixture.prompts.setConflicts([(window, conflict)])
        try await fixture.settle()
        #expect(fixture.prompts.prompt(in: window) != nil && fixture.screen.begun == 0)

        // Its own question comes although theirs are in front of it.
        let reply = fixture.ask()
        let sheet = try await fixture.sheet()
        #expect(sheet.secureField != nil)
        fixture.test.cancel()
        decision.cancel()
        _ = await reply.value
        _ = await decision.value
        await connect.value
    }

    // MARK: - One sheet after another

    @Test("Another question ends the sheet before it opens its own, in which nothing typed is left")
    func nextCredential() async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        let first = fixture.ask()
        let sheet = try await fixture.sheet()
        try sheet.type("half a secret")
        let second = fixture.ask(.oneTimeCode)
        try await fixture.settle()
        #expect(screen.sheet === sheet && screen.begun == 1, "One sheet at a time")
        first.cancel()
        // The screen records an issue if the next one begins before the first one ends.
        try await wait("The next sheet") { screen.begun == 2 }
        let next = try #require(screen.sheet)
        #expect(next !== sheet && screen.ended == 1)
        #expect(isEmptied(next) && isEmptied(sheet))
        second.cancel()
        _ = await second.value
    }

    @Test("Another host key question starts at its first step with a closed guard")
    func nextHostKey() async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        let first = fixture.askHostKey(Self.changed)
        let sheet = try await fixture.sheet()
        await fixture.passGuard()
        let replace = { try sheet.elements.press(button: "Replace Trusted Key…") }
        try await fixture.press(replace) { !sheet.elements.hasButton("Copy Details") }
        await fixture.passGuard()
        let second = fixture.askHostKey(
            .changed(
                TrustedHostKey(
                    fingerprint: "SHA256:older", trustedAt: nil, file: "/home/x/known_hosts", line: 2,
                    isReplaceable: true)))
        first.cancel()
        try await wait("The next sheet") { screen.begun == 2 }
        let next = try #require(screen.sheet)
        #expect(next !== sheet && next.elements.hasButton("Copy Details"))
        next.pressReturn()
        try await fixture.settle()
        #expect(screen.sheet === next, "The new guard is closed")
        second.cancel()
        #expect(await second.value == .cancel)
    }

    // MARK: - The panel

    @Test("The sheet can be key but not main, holds up no quit, has its size, and brings nothing to the front")
    func panel() async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        let reply = fixture.ask()
        let sheet = try await fixture.sheet()
        #expect(sheet.styleMask.contains(.titled))
        #expect(sheet.canBecomeKey && !sheet.canBecomeMain)
        #expect(!sheet.preventsApplicationTerminationWhenModal)
        #expect(!sheet.hidesOnDeactivate && !sheet.isReleasedWhenClosed)
        // As it opens, before anything has laid it out.
        #expect(sheet.frame.width == CredentialSheet.contentWidth + 40 && sheet.frame.height > 100)
        try await fixture.settle()
        #expect(!NSApplication.shared.isActive)
        for window in [sheet, screen.parent] {
            #expect(!window.isVisible && !window.isKeyWindow && !window.isMainWindow)
        }
        #expect(screen.sheet === sheet && fixture.test.question != nil, "It answers nothing by itself")
        reply.cancel()
        _ = await reply.value
    }

    private final class FocusView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test("The focus goes back to the view that had it")
    func focus() async throws {
        let fixture = try await Fixture.running()
        let parent = fixture.screen.parent
        let view = FocusView()
        parent.contentView?.addSubview(view)
        #expect(parent.makeFirstResponder(view))
        let reply = fixture.ask()
        _ = try await fixture.sheet()
        #expect(parent.makeFirstResponder(nil))
        reply.cancel()
        try await wait("No sheet") { fixture.screen.sheet == nil }
        #expect(parent.firstResponder === view)
    }

    // MARK: - The end

    enum End: CaseIterable { case void, cancel, connectFails, success, windowHidden, takeDown }

    @Test(
        "Whatever ends the sheet, what was typed goes with it, and the emptied panel answers nothing",
        arguments: End.allCases)
    func ending(_ end: End) async throws {
        let fixture = try await Fixture.running()
        let screen = fixture.screen
        let reply = fixture.ask()
        let sheet = try await fixture.sheet()
        try sheet.type("half a secret")
        switch end {
        case .void: reply.cancel()
        case .cancel: fixture.test.cancel()
        case .connectFails: fixture.engine.endConnect(with: .failure(VFSError.connectionRefused))
        case .success:
            fixture.report(.connected)
            fixture.engine.endConnect(with: .success(.done))
        case .windowHidden:
            screen.isShown = false
            screen.post(NSWindow.didChangeOcclusionStateNotification)
        case .takeDown:
            fixture.presenter.takeDown()
            #expect(screen.sheet == nil)
            screen.post(NSWindow.didBecomeKeyNotification)
        }
        try await wait("No sheet") { screen.sheet == nil }
        #expect(isEmptied(sheet))
        sheet.pressEscape()
        try sheet.type("more")
        sheet.pressReturn()
        try await fixture.settle()
        #expect(screen.begun == 1 && screen.ended == 1)
        switch end {
        case .void: #expect(fixture.test.state == .testing)
        case .cancel: #expect(fixture.test.state == .idle)
        case .connectFails: #expect(fixture.test.state == .failed(.connectionRefused))
        case .success: #expect(fixture.test.state == .succeeded(after: nil))
        case .windowHidden, .takeDown:
            #expect(fixture.test.question != nil, "Nothing is answered here")
            fixture.test.cancel()
        }
        let isCancelled = await reply.value == nil
        #expect(isCancelled)
    }

    @Test("After the limit no sheet opens, and the next test has its own")
    func limit() async throws {
        let fixture = try await Fixture.running()
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .seconds(30))
        try await wait("The limit") { fixture.test.state == .failed(.timedOut) }
        #expect(await fixture.askHostKey().value == .cancel)
        try await fixture.settle()
        #expect(fixture.screen.begun == 0)

        try await fixture.start()
        let decision = fixture.askHostKey()
        _ = try await fixture.sheet()
        fixture.test.cancel()
        try await wait("No sheet") { fixture.screen.sheet == nil }
        #expect(await decision.value == .cancel)
    }
}
