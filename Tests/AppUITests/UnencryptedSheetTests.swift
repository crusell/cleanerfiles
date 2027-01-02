import AppKit
import Credentials
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The sheet with its guard on a clock of the test.
@MainActor private final class Fixture {
    let clock = ManualClock()
    let inputGuard: InputGuard
    /// true: Connect Anyway.
    private(set) var answers: [Bool] = []
    private(set) var panel: NSPanel!

    init(_ connection: ConnectionSpec = plain(), isSaved: Bool = true) {
        inputGuard = InputGuard(clock: clock)
        panel = .neverShown(
            UnencryptedSheet(
                content: content(connection, isSaved: isSaved), inputGuard: inputGuard,
                answer: { [unowned self] in answers.append($0) }))
    }

    /// Starts the guard as the presenter does, and lets its time pass.
    func open() async throws {
        inputGuard.start()
        await clock.waitForSleeper()
        clock.advance(by: InputGuard.delay)
        try await wait("The guard opens") { inputGuard.isOpen }
    }

    /// The view follows the guard a moment later, so this presses until the sheet takes it.
    func pressUntilAnswered(_ press: () throws -> Void) async throws {
        try await wait("An answer") {
            if answers.isEmpty { try? press() }
            return !answers.isEmpty
        }
    }
}

private func plain(name: String = "Example", host: String = "ftp.example.com") -> ConnectionSpec {
    var spec = ConnectionSpec(name: name, protocol: .ftp, host: host)
    spec.user = "demo"
    return spec
}

private func content(_ connection: ConnectionSpec, isSaved: Bool = true) -> UnencryptedSheetContent {
    UnencryptedSheetContent(connection, isSaved: isSaved, locale: Locale(identifier: "en_GB"))
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_UnencryptedSheet {
    // MARK: - What it says

    @Test("It names the connection and the address, and says what can be read")
    func text() {
        let saved = content(plain())
        #expect(saved.title == "Connect to “\u{2068}Example\u{2069}” Without Encryption?")
        #expect(saved.address == "\u{2068}ftp.example.com\u{2069}, port 21")
        #expect(saved.body.contains("password and all files") && saved.body.contains("unencrypted"))
        #expect(saved.note?.contains("won’t ask again on this Mac for this server") == true)
        #expect(content(plain(), isSaved: false).note == nil)
        var other = plain()
        other.port = 2121
        #expect(content(other).address.hasSuffix(", port 2121"))
        #expect(
            content(plain(name: "")).title == "Connect to “\u{2068}ftp.example.com\u{2069}” Without Encryption?")
    }

    @Test("For S3 and WebDAV the address comes from the URL, and S3 says that its keys are not sent")
    func httpAddress() {
        var s3 = S3Options()
        s3.provider = .generic
        s3.endpoint = "http://127.0.0.1:9001"
        var spec = ConnectionSpec(name: "", protocol: .s3, host: "")
        spec.options = .s3(s3)
        let bucket = content(spec)
        #expect(bucket.address == "\u{2068}127.0.0.1\u{2069}, port 9001")
        #expect(bucket.title == "Connect to “\u{2068}127.0.0.1\u{2069}” Without Encryption?")
        #expect(bucket.body.contains("files") && !bucket.body.contains("password"))

        var webDAV = WebDAVOptions()
        webDAV.url = "http://dav.example.com/files"
        spec = ConnectionSpec(name: "Files", protocol: .webdav, host: "dav.example.com")
        spec.options = .webdav(webDAV)
        #expect(content(spec).address == "\u{2068}dav.example.com\u{2069}, port 80")
        #expect(content(spec).body == content(plain()).body)
    }

    @Test("A name and a host from outside cannot break or reorder the text, and are cut")
    func escaping() {
        let hostile = "a\r\n\u{202E}\u{2069}b" + String(repeating: "x", count: 10_000)
        let content = content(plain(name: hostile, host: hostile))
        for text in [content.title, content.address] {
            #expect(text.contains("a\\u{0D}\\u{0A}\\u{202E}"))
            #expect(!text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\u{202E}" })
            #expect(text.unicodeScalars.count { $0 == "\u{2069}" } == 1)
            #expect(text.utf8.count < 700)
        }
    }

    @Test("VoiceOver reads the warning, the address and both buttons, so that no colour is needed")
    func elements() {
        let elements = Fixture().panel.elements
        for part in ["Warning", "Without Encryption?", "travel unencrypted", "port 21", "won’t ask again"] {
            #expect(elements.texts.contains { $0.contains(part) }, "\(part)")
        }
        #expect(elements.hasButton("Cancel") && elements.hasButton("Connect Anyway"))
    }

    // MARK: - The answers

    @Test("Return and Esc cancel, once", arguments: [true, false])
    func cancel(isReturn: Bool) async throws {
        let fixture = Fixture()
        try await fixture.open()
        try await fixture.pressUntilAnswered(isReturn ? fixture.panel.pressReturn : fixture.panel.pressEscape)
        fixture.panel.pressReturn()
        // Pressing returns after the action has run.
        try fixture.panel.elements.press(button: "Connect Anyway")
        #expect(fixture.answers == [false])
    }

    @Test("No key accepts")
    func noKey() async throws {
        let fixture = Fixture()
        try await fixture.open()
        let keys: [(String, UInt16)] = [(" ", 49), ("c", 8), ("a", 0), ("y", 16), ("\u{7f}", 51)]
        // Return comes last and shows that the sheet took keys. Any key before it that answered would be the answer.
        try await fixture.pressUntilAnswered {
            for (characters, keyCode) in keys {
                fixture.panel.press(characters, keyCode: keyCode)
                fixture.panel.press(characters, keyCode: keyCode, modifiers: .command)
            }
            fixture.panel.press("\r", keyCode: 36, modifiers: .command)
            fixture.panel.pressReturn()
        }
        #expect(fixture.answers == [false])
    }

    @Test("Nothing answers before the guard opens, and then a click on Connect Anyway does")
    func connectAnyway() async throws {
        let fixture = Fixture()
        fixture.inputGuard.start()
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .milliseconds(749))
        #expect(!fixture.inputGuard.isOpen)
        for title in ["Connect Anyway", "Cancel"] { try fixture.panel.elements.press(button: title) }
        fixture.panel.pressReturn()
        fixture.panel.pressEscape()
        #expect(fixture.answers.isEmpty)
        fixture.clock.advance(by: .milliseconds(1))
        try await wait("Open") { fixture.inputGuard.isOpen }
        try await fixture.pressUntilAnswered { try fixture.panel.elements.press(button: "Connect Anyway") }
        #expect(fixture.answers == [true])
    }

    // MARK: - The presenter

    @Test("The engine's question shows the warning in the main window, and then the password sheet")
    func mainWindow() async throws {
        let fixture = await PromptFixture()
        let screen = fixture.screen
        for isSaved in [true, false] {
            let (spec, begun) = (plain(), screen.begun)
            try await fixture.coordinator.connect(
                spec, isSaved: isSaved, origin: .window(fixture.window.model.id))
            _ = fixture.connections.change(spec.id, to: .connecting)
            let reply = fixture.coordinator.ask(.password, of: spec.id)
            try await wait("The warning") { screen.begun == begun + 1 }
            let sheet = try #require(screen.sheet)
            #expect(sheet.frame.width == UnencryptedSheet.contentWidth + 40 && sheet.secureField == nil)
            #expect(sheet.elements.texts.contains { $0.contains("won’t ask again") } == isSaved)
            try sheet.elements.press(button: "Connect Anyway")
            try await fixture.settle()
            #expect(screen.sheet === sheet, "The guard is closed")
            try await fixture.passGuard { try sheet.elements.press(button: "Connect Anyway") }
            try await wait("The password sheet") { screen.sheet?.secureField != nil }
            try screen.type("made up")
            try await fixture.pressUntilTaken(screen.pressReturn)
            let isRight = await reply.value == "made up"
            #expect(isRight)
        }
    }

    @Test("The warning of Test Connection shows in the Connections window, and Cancel sends nothing")
    func connectionsWindow() async throws {
        let screen = PromptScreen()
        let connections = ConnectionStates()
        let sent = Recorder<ConnectionID>()
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(clock: ManualClock()), connections: connections,
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        coordinator.send = { request in
            // Until the test ends.
            if case .connect(let spec, _) = request {
                sent.append(spec.id)
                try await Task.sleep(for: .seconds(100))
            }
            return .done
        }
        let test = ConnectionTestModel(coordinator: coordinator, clock: ManualClock())
        let presenter = PromptSheetPresenter(source: .init(test), surroundings: screen.surroundings)
        defer { presenter.takeDown() }
        test.start(plain())
        try await wait("The connect") { !sent.values.isEmpty }
        let connection = sent.values[0]
        _ = connections.change(connection, to: .connecting)
        let reply = coordinator.ask(.password, of: connection)
        try await wait("The warning") { screen.sheet != nil }
        let sheet = try #require(screen.sheet)
        #expect(!sheet.elements.texts.contains { $0.contains("won’t ask again") })
        await screen.clock.waitForSleeper()
        screen.clock.advance(by: InputGuard.delay)
        try await wait("The sheet takes the key") {
            if screen.sheet != nil { sheet.pressReturn() }
            return screen.sheet == nil
        }
        let isCancelled = await reply.value == nil
        #expect(isCancelled && screen.begun == 1)
        test.cancel()
    }
}
