import AppKit
import Diagnostics
import EngineProtocol
import Foundation
import SwiftUI
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The sheet in a panel that is never ordered in, and what it answered.
@MainActor private final class Fixture {
    private let panel: NSPanel
    private(set) var submitted: [(secret: String, remember: Bool)] = []
    private(set) var cancelled = 0

    init(_ question: CredentialQuestion) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let box = Box()
        let hosting = NSHostingController(
            rootView: CredentialSheet(
                content: CredentialSheetContent(question),
                submit: { secret, remember in box.submit?(secret, remember) }, cancel: { box.cancel?() }))
        hosting.sizingOptions = .preferredContentSize
        panel = NSPanel(contentViewController: hosting)
        panel.styleMask = .titled
        panel.isReleasedWhenClosed = false
        panel.setContentSize(hosting.view.fittingSize)
        box.submit = { [unowned self] secret, remember in
            submitted.append((secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }, remember))
        }
        box.cancel = { [unowned self] in cancelled += 1 }
    }

    @MainActor private final class Box {
        var submit: ((Secret, Bool) -> Void)?
        var cancel: (() -> Void)?
    }

    var isVisible: Bool { panel.isVisible || panel.isKeyWindow }

    var field: NSSecureTextField? {
        func find(_ view: NSView) -> NSSecureTextField? {
            view as? NSSecureTextField ?? view.subviews.lazy.compactMap(find).first
        }
        return panel.contentView.flatMap(find)
    }

    func type(_ text: String) throws {
        panel.layoutIfNeeded()
        let field = try #require(field)
        #expect(panel.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    private func press(_ characters: String, keyCode: UInt16) {
        panel.layoutIfNeeded()
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: keyCode)!
        _ = panel.performKeyEquivalent(with: event)
    }

    func pressReturn() { press("\r", keyCode: 36) }
    func pressEscape() { press("\u{1b}", keyCode: 53) }

    /// Lets the view follow a change.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

private func question(
    _ kind: CredentialKind, user: String? = "deploy", keyPath: String? = nil, offersRemember: Bool = true,
    note: CredentialQuestion.Note? = nil, prompt: String = "Code: "
) -> CredentialQuestion {
    var spec = ConnectionSpec(protocol: .sftp, host: "web01.example.com")
    spec.user = user
    return CredentialQuestion(
        request: CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: prompt), connection: spec,
        keyPath: keyPath, offersRemember: offersRemember, note: note)
}

private func content(_ question: CredentialQuestion) -> CredentialSheetContent {
    CredentialSheetContent(question, locale: Locale(identifier: "en_GB"))
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_CredentialSheet {
    @Test("Password: title, subtitle, user and buttons; the prompt of the server is not shown")
    func password() {
        let content = content(question(.password))
        #expect(content.title == "Enter the Password for “\u{2068}deploy\u{2069}”")
        #expect(content.subtitle == "\u{2068}web01.example.com\u{2069} · SFTP")
        #expect(content.user == "\u{2068}deploy\u{2069}")
        #expect(content.fieldLabel == "Password")
        #expect(content.submitTitle == "Connect" && content.cancelTitle == "Cancel")
        #expect(content.rememberTitle == "Remember in Keychain")
        #expect(content.message == nil && content.quote == nil && content.quoteSource == nil)
    }

    @Test("Without a user the host is named and there is no user row")
    func noUser() {
        let content = content(question(.password, user: nil))
        #expect(content.title == "Enter the Password for “\u{2068}web01.example.com\u{2069}”")
        #expect(content.user == nil)
    }

    @Test("A passphrase names the file of the key")
    func passphrase() {
        let content = content(question(.keyPassphrase, keyPath: "/home/x/.ssh/id_ed25519"))
        #expect(content.title == "Enter the Passphrase for “\u{2068}id_ed25519\u{2069}”")
        #expect(content.fieldLabel == "Passphrase" && content.submitTitle == "Connect")
        #expect(content.rememberTitle != nil)
    }

    @Test(
        "A code is never remembered, whatever the flag says, and so is any other kind",
        arguments: [CredentialKind.oneTimeCode, .s3SecretKey, .s3SessionToken, .archivePassword])
    func code(kind: CredentialKind) {
        let content = content(question(kind, offersRemember: true))
        #expect(content.title == "Verification Code")
        #expect(content.submitTitle == "Continue")
        #expect(content.rememberTitle == nil)
        #expect(content.quote == "“\u{2068}Code: \u{2069}”")
        #expect(content.quoteSource?.contains("server") == true)
    }

    @Test("No checkbox when the question offers none")
    func noRemember() {
        #expect(content(question(.password, offersRemember: false)).rememberTitle == nil)
        #expect(content(question(.keyPassphrase, offersRemember: false)).rememberTitle == nil)
    }

    @Test("A rejected secret and a changed address have their message")
    func notes() {
        #expect(content(question(.password, note: .rejected)).message == "That password wasn’t accepted.")
        #expect(content(question(.keyPassphrase, note: .rejected)).message == "That passphrase wasn’t accepted.")
        #expect(content(question(.oneTimeCode, note: .rejected)).message == "That code wasn’t accepted.")
        #expect(
            content(question(.password, note: .endpointChanged)).message
                == "The address or user of this connection has changed since this password was saved.")
    }

    @Test("An empty field cannot be submitted, and there is one answer only")
    func submitting() async throws {
        let fixture = Fixture(question(.password))
        try await fixture.settle()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.submitted.isEmpty)
        try fixture.type("open sesame")
        try await fixture.settle()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.submitted.count == 1)
        #expect(fixture.submitted.first?.secret == "open sesame" && fixture.submitted.first?.remember == true)
        #expect(fixture.field?.stringValue == "", "The field is emptied")
        try fixture.type("again")
        try await fixture.settle()
        fixture.pressReturn()
        fixture.pressEscape()
        try await fixture.settle()
        #expect(fixture.submitted.count == 1 && fixture.cancelled == 0)
        #expect(!fixture.isVisible)
    }

    @Test("A code is submitted without Remember")
    func submittingCode() async throws {
        let fixture = Fixture(question(.oneTimeCode, offersRemember: true))
        try await fixture.settle()
        try fixture.type("123456")
        try await fixture.settle()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.submitted.first?.remember == false)
    }

    @Test("Escape cancels once, and nothing is submitted afterwards")
    func cancelling() async throws {
        let fixture = Fixture(question(.password))
        try await fixture.settle()
        try fixture.type("x")
        fixture.pressEscape()
        try await fixture.settle()
        fixture.pressEscape()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.cancelled == 1 && fixture.submitted.isEmpty)
    }

    @Test("The password field is focused when the sheet appears")
    func focus() async throws {
        let fixture = Fixture(question(.password))
        try await fixture.settle()
        let field = try #require(fixture.field)
        #expect(field.currentEditor() != nil)
    }
}
