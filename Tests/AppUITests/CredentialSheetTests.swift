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
    private(set) var panel: NSPanel!
    private(set) var submitted: [(secret: String, remember: Bool)] = []
    private(set) var tokens: [String?] = []
    private(set) var cancelled = 0

    init(_ question: CredentialQuestion) {
        panel = .neverShown(
            CredentialSheet(
                content: CredentialSheetContent(question),
                submit: { [unowned self] secret, token, remember in
                    submitted.append((secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }, remember))
                    tokens.append(token?.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
                }, cancel: { [unowned self] in cancelled += 1 }))
    }

    var isVisible: Bool { panel.isVisible || panel.isKeyWindow }

    var field: NSSecureTextField? { panel.secureField }
    func type(_ text: String, field: Int = 0) throws { try panel.type(text, field: field) }
    func pressReturn() { panel.pressReturn() }
    func pressEscape() { panel.pressEscape() }

    /// Lets the view follow a change.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

private func question(
    _ kind: CredentialKind, user: String? = "deploy", offersRemember: Bool = true,
    note: CredentialQuestion.Note? = nil, prompt: String = "Code: "
) -> CredentialQuestion {
    var spec = ConnectionSpec(protocol: .sftp, host: "web01.example.com")
    spec.user = user
    return CredentialQuestion(
        request: CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: prompt), connection: spec,
        offersRemember: offersRemember, note: note)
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
        let content = content(question(.keyPassphrase, prompt: "Enter passphrase for key '/home/x/.ssh/id_ed25519': "))
        #expect(content.title == "Enter the Passphrase for “\u{2068}id_ed25519\u{2069}”")
        #expect(content.fieldLabel == "Passphrase" && content.submitTitle == "Connect")
        #expect(content.rememberTitle != nil)
    }

    @Test(
        "A code is never remembered, whatever the flag says, and neither is the password of an archive",
        arguments: [CredentialKind.oneTimeCode, .archivePassword])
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

    private func keys(_ kind: CredentialKind, sessionToken: Bool) -> CredentialQuestion {
        var spec = ConnectionSpec(name: "Garage", protocol: .s3, host: "ignored")
        spec.user = "GKEXAMPLEKEYID"
        var s3 = S3Options()
        s3.provider = .generic
        s3.endpoint = "http://127.0.0.1:9001"
        s3.useSessionToken = sessionToken
        spec.options = .s3(s3)
        return CredentialQuestion(
            request: CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: "GKEXAMPLEKEYID"),
            connection: spec, offersRemember: true, note: .rejected)
    }

    @Test("S3 keys: the access key ID, the secret key, a token field when the connection uses one, and Remember")
    func s3Keys() {
        let plain = content(keys(.s3SecretKey, sessionToken: false))
        #expect(plain.title == "Enter the Access Keys for “\u{2068}Garage\u{2069}”")
        #expect(plain.subtitle == "\u{2068}127.0.0.1\u{2069} · S3")
        #expect(plain.userLabel == "Access Key ID" && plain.user == "\u{2068}GKEXAMPLEKEYID\u{2069}")
        #expect(plain.fieldLabel == "Secret Key" && plain.tokenLabel == nil)
        #expect(plain.rememberTitle == "Remember in Keychain" && plain.submitTitle == "Connect")
        #expect(plain.quote == nil && plain.message == "Those keys weren’t accepted.")
        #expect(content(keys(.s3SecretKey, sessionToken: true)).tokenLabel == "Session Token")

        let token = content(keys(.s3SessionToken, sessionToken: true))
        #expect(token.title == "Enter the Session Token" && token.fieldLabel == "Session Token")
        #expect(token.rememberTitle == nil && token.quote == nil && token.submitTitle == "Connect")
        #expect(token.tokenLabel == nil)
    }

    @Test("With a token field both fields must be filled, and both are submitted")
    func submittingKeys() async throws {
        let fixture = Fixture(keys(.s3SecretKey, sessionToken: true))
        try await fixture.settle()
        try fixture.type("secret")
        try await fixture.settle()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.submitted.isEmpty, "The token is missing")
        try fixture.type("token", field: 1)
        try await fixture.settle()
        fixture.pressReturn()
        try await fixture.settle()
        #expect(fixture.submitted.first?.secret == "secret" && fixture.tokens == ["token"])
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
