import AppKit
import Diagnostics
import Foundation
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A host key sheet with its guard on a clock of the test.
@MainActor private final class Fixture {
    let clock = ManualClock()
    let inputGuard: InputGuard
    private(set) var decisions: [HostKeyDecision] = []
    private(set) var copied: [String] = []
    private(set) var panel: NSPanel!

    init(_ request: HostKeyRequest, confirming: Bool = false) {
        inputGuard = InputGuard(clock: clock)
        panel = .neverShown(
            HostKeySheet(
                request: request, inputGuard: inputGuard, confirming: confirming,
                copy: { [unowned self] in copied.append($0) },
                answer: { [unowned self] in decisions.append($0) }))
    }

    var isVisible: Bool { panel.isVisible || panel.isKeyWindow }
    func pressReturn() { panel.pressReturn() }
    func pressEscape() { panel.pressEscape() }

    /// The keys that a button could have, with the two that close a sheet last or not at all.
    func pressOtherKeys() {
        for (characters, keyCode): (String, UInt16) in [(" ", 49), ("r", 15), ("c", 8), ("y", 16), ("\u{7f}", 51)] {
            panel.press(characters, keyCode: keyCode)
            panel.press(characters, keyCode: keyCode, modifiers: .command)
        }
        panel.press("\r", keyCode: 36, modifiers: .command)
    }

    /// Starts the guard as the presenter does, and lets its time pass.
    func open() async throws {
        inputGuard.start()
        try await pass()
    }

    func pass() async throws {
        await clock.waitForSleeper()
        clock.advance(by: InputGuard.delay)
        try await wait("The guard opens") { inputGuard.isOpen }
        try await settle()
    }

    /// Lets the view follow a change.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

private let britain = Locale(identifier: "en_GB")
private let offered = "SHA256:Q7dkP0s2NfUaXy4LwB9eHhR1mCz6vJtK3oGi8ZpTqE"
private let trusted = "SHA256:n3XqLr0Vb1h2c7yE5aKqP9dZ8sTfGJmWxUw9mT4oYcA"

private func request(_ state: HostKeyState, host: String = "web01.example.com") -> HostKeyRequest {
    HostKeyRequest(
        connection: ConnectionID(), host: host, port: 2222, keyType: "ED25519", fingerprint: offered, state: state)
}

private func changed(isReplaceable: Bool = true, fingerprint: String? = trusted) -> HostKeyRequest {
    request(
        .changed(
            TrustedHostKey(
                fingerprint: fingerprint, trustedAt: Date(timeIntervalSince1970: 1_788_436_800),
                file: "/home/x/known_hosts", line: 12, isReplaceable: isReplaceable)))
}

private func content(_ request: HostKeyRequest) -> HostKeySheetContent {
    HostKeySheetContent(request, locale: britain, timeZone: .gmt)
}

/// A certificate sheet with its guard on a clock of the test.
@MainActor private final class CertificateFixture {
    let clock = ManualClock()
    let inputGuard: InputGuard
    private(set) var decisions: [CertificateDecision] = []
    private(set) var panel: NSPanel!

    init(_ request: CertificateRequest, confirming: Bool = false) {
        inputGuard = InputGuard(clock: clock)
        panel = .neverShown(
            CertificateSheet(
                request: request, inputGuard: inputGuard, confirming: confirming,
                answer: { [unowned self] in decisions.append($0) }))
    }

    var elements: [AccessibleElement] { panel.elements }

    func pressOtherKeys() {
        for (characters, keyCode): (String, UInt16) in [(" ", 49), ("r", 15), ("c", 8), ("y", 16), ("\u{7f}", 51)] {
            panel.press(characters, keyCode: keyCode)
            panel.press(characters, keyCode: keyCode, modifiers: .command)
        }
        panel.press("\r", keyCode: 36, modifiers: .command)
    }

    func open() async throws {
        inputGuard.start()
        try await pass()
    }

    func pass() async throws {
        await clock.waitForSleeper()
        clock.advance(by: InputGuard.delay)
        try await wait("The guard opens") { inputGuard.isOpen }
        try await settle()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

private let problems: [CertificateProblem] = [.untrustedIssuer, .hostNameMismatch, .notValidNow, .pinChanged]

private func summary(_ subject: String = "web01.example.com", issuer: String = "Example CA") -> CertificateSummary {
    CertificateSummary(
        subject: subject, issuer: issuer, notBefore: Date(timeIntervalSince1970: 1_767_225_600),
        notAfter: Date(timeIntervalSince1970: 1_798_761_600), sha256: Data((0..<32).map { $0 &* 9 }))
}

private func certificate(
    _ problem: CertificateProblem, host: String = "web01.example.com", chain: [CertificateSummary] = [summary()]
) -> CertificateRequest {
    CertificateRequest(connection: ConnectionID(), host: host, port: 990, chain: chain, problem: problem)
}

private func content(_ request: CertificateRequest) -> CertificateSheetContent {
    CertificateSheetContent(request, locale: britain, timeZone: .gmt)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_TrustPrompts {
    @Test("An unknown key shows host, port, key type and fingerprint")
    func unknownContent() {
        let content = content(request(.unknown))
        #expect(content.title == "Verify the Identity of “\u{2068}web01.example.com\u{2069}”")
        #expect(content.body.contains("first time"))
        #expect(content.address == "\u{2068}web01.example.com\u{2069}, port 2222")
        #expect(content.keyType == "\u{2068}ED25519\u{2069}")
        #expect(content.fingerprint == offered)
        #expect(content.changed == nil)
    }

    @Test("A changed key shows both keys and the date, and Copy Details has both and the host")
    func changedContent() throws {
        let content = content(changed())
        #expect(content.title == "The Host Key for “\u{2068}web01.example.com\u{2069}” Has Changed")
        #expect(content.body.contains("did not connect"))
        let key = try #require(content.changed)
        #expect(key.trustedFingerprint == trusted)
        #expect(key.trustedOn == "Trusted on 3 Sept 2026" || key.trustedOn == "Trusted on 3 Sep 2026")
        #expect(key.obstacle == nil)
        #expect(key.confirmTitle == "Replace the trusted key for “\u{2068}web01.example.com\u{2069}”?")
        for part in ["web01.example.com", "2222", trusted, offered, "ED25519"] {
            #expect(key.details.contains(part))
        }
    }

    @Test("A key that cannot be replaced names the file and the line, and an unknown old fingerprint says so")
    func notReplaceable() throws {
        let key = try #require(content(changed(isReplaceable: false, fingerprint: nil)).changed)
        let obstacle = try #require(key.obstacle)
        #expect(obstacle.contains("/home/x/known_hosts") && obstacle.contains("line 12"))
        #expect(obstacle.contains("yourself"))
        #expect(key.trustedFingerprint == "Not known")
    }

    @Test("What comes from outside cannot break or reorder the text")
    func escaping() {
        let content = content(request(.unknown, host: "a\u{202E}b\nc"))
        #expect(content.title.contains("a\\u{202E}b\\u{0A}c"))
        #expect(!content.title.contains("\n") && !content.title.contains("\u{202E}"))
        #expect(!content.address.contains("\u{202E}"))
    }

    @Test("Server-supplied prompt text is shown as quoted plain text, on one line and cut")
    func quotedPrompt() throws {
        var spec = ConnectionSpec(protocol: .sftp, host: "web01.example.com")
        spec.user = "deploy"
        let prompt =
            "**bold** [link](https://example.com)\r\n\tEnter your password\u{202E}\u{2028}"
            + String(repeating: "x", count: 10_000)
        let question = CredentialQuestion(
            request: CredentialRequest(kind: .oneTimeCode, fileSystem: .connection(spec.id), prompt: prompt),
            connection: spec, offersRemember: false, note: nil)
        let quote = try #require(CredentialSheetContent(question, locale: britain).quote)
        #expect(quote.hasPrefix("“\u{2068}**bold** [link](https://example.com)"))
        #expect(quote.hasSuffix("\u{2069}”"))
        #expect(quote.contains("\\u{0D}\\u{0A}\\u{09}") && quote.contains("\\u{202E}\\u{2028}"))
        #expect(
            !quote.unicodeScalars.contains {
                CharacterSet.newlines.union(.controlCharacters).contains($0) && $0 != "\u{2068}" && $0 != "\u{2069}"
            })
        #expect(quote.utf8.count - "\u{2068}“”\u{2069}".utf8.count <= 512)
        // The view shows the same characters, so it has made no markup of them.
        let panel = NSPanel.neverShown(
            CredentialSheet(content: CredentialSheetContent(question), submit: { _, _ in }, cancel: {}))
        #expect(panel.elements.texts.contains { $0.contains("deploy") })
        #expect(panel.elements.texts.contains { $0.contains("**bold** [link](https://example.com)") })
    }

    @Test("VoiceOver reads the address, the type and the fingerprint of a new key")
    func unknownElements() {
        let texts = Fixture(request(.unknown)).panel.elements.texts
        for part in ["web01.example.com\u{2069}, port 2222", "ED25519", offered] {
            #expect(texts.contains { $0.contains(part) }, "\(part)")
        }
    }

    @Test(
        "VoiceOver reads both keys of a changed one, and the type of the offered key only, which is all that is known")
    func changedElements() throws {
        let texts = Fixture(changed()).panel.elements.texts
        let trustedKey = try #require(texts.firstIndex { $0.contains(trusted) })
        let offeredHeading = try #require(texts.firstIndex(of: "Offered key"))
        let type = try #require(texts.firstIndex { $0.contains("ED25519") })
        let offeredKey = try #require(texts.firstIndex { $0.contains(offered) })
        #expect(trustedKey < offeredHeading && offeredHeading < type && type < offeredKey)
        #expect(texts.count { $0.contains("ED25519") } == 1)
    }

    @Test(
        "No button does anything before the guard opens, and then each does its own",
        arguments: [
            ("Trust and Connect", HostKeyDecision.trust), ("Connect Once", .connectOnce), ("Cancel", .cancel),
            ("Copy Fingerprint", nil),
        ])
    func buttons(title: String, decision: HostKeyDecision?) async throws {
        let fixture = Fixture(request(.unknown))
        try fixture.panel.elements.press(button: title)
        fixture.inputGuard.start()
        try await fixture.settle()
        try fixture.panel.elements.press(button: title)
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty && fixture.copied.isEmpty)
        try await fixture.pass()
        try fixture.panel.elements.press(button: title)
        try await fixture.settle()
        #expect(fixture.decisions == (decision.map { [$0] } ?? []))
        #expect(fixture.copied == (decision == nil ? [offered] : []))
    }

    @Test("Replace takes two clicks, and each waits for the guard")
    func replaceButtons() async throws {
        let fixture = Fixture(changed())
        let panel = try #require(fixture.panel)
        for title in ["Replace Trusted Key…", "Copy Details", "Disconnect"] { try panel.elements.press(button: title) }
        try await fixture.settle()
        #expect(!panel.elements.hasButton("Replace and Connect") && fixture.decisions.isEmpty && fixture.copied.isEmpty)

        try await fixture.open()
        try panel.elements.press(button: "Copy Details")
        try panel.elements.press(button: "Replace Trusted Key…")
        try await wait("The confirmation step") { panel.elements.hasButton("Replace and Connect") }
        #expect(!fixture.inputGuard.isOpen && fixture.copied.count == 1)
        try await fixture.settle()
        try panel.elements.press(button: "Replace and Connect")
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty)
        try await fixture.pass()
        try panel.elements.press(button: "Replace and Connect")
        try await wait("An answer") { !fixture.decisions.isEmpty }
        #expect(fixture.decisions == [.replace])
    }

    @Test("First use: Return trusts, which is the default, and only once")
    func unknownReturn() async throws {
        let fixture = Fixture(request(.unknown))
        try await fixture.open()
        fixture.pressReturn()
        try await wait("An answer") { !fixture.decisions.isEmpty }
        fixture.pressReturn()
        fixture.pressEscape()
        try await fixture.settle()
        #expect(fixture.decisions == [.trust])
        #expect(!fixture.isVisible)
    }

    @Test("First use: Esc cancels, and no other key connects once")
    func unknownEscape() async throws {
        let fixture = Fixture(request(.unknown))
        try await fixture.open()
        fixture.pressOtherKeys()
        try await fixture.settle()
        #expect(!fixture.decisions.contains(.connectOnce) && !fixture.decisions.contains(.replace))
        let other = Fixture(request(.unknown))
        try await other.open()
        other.pressEscape()
        try await wait("An answer") { !other.decisions.isEmpty }
        #expect(other.decisions == [.cancel])
    }

    @Test("Changed key: Return and Esc disconnect", arguments: [true, false], [true, false])
    func changedDefault(isReturn: Bool, isReplaceable: Bool) async throws {
        let fixture = Fixture(changed(isReplaceable: isReplaceable))
        try await fixture.open()
        if isReturn { fixture.pressReturn() } else { fixture.pressEscape() }
        try await wait("An answer") { !fixture.decisions.isEmpty }
        #expect(fixture.decisions == [.cancel])
    }

    @Test("Changed key: no other key equivalent replaces, in either step", arguments: [false, true])
    func noReplaceKey(confirming: Bool) async throws {
        let fixture = Fixture(changed(), confirming: confirming)
        try await fixture.open()
        fixture.pressOtherKeys()
        try await fixture.settle()
        #expect(!fixture.decisions.contains(.replace))
    }

    @Test("In the confirmation step Return and Esc go back, which starts the guard again", arguments: [true, false])
    func confirmationGoesBack(isReturn: Bool) async throws {
        let fixture = Fixture(changed(), confirming: true)
        try await fixture.open()
        if isReturn { fixture.pressReturn() } else { fixture.pressEscape() }
        try await wait("Back, and closed again") { !fixture.inputGuard.isOpen }
        #expect(fixture.decisions.isEmpty)
        try await fixture.settle()
        fixture.pressReturn()
        fixture.pressEscape()
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty)
        try await fixture.pass()
        fixture.pressReturn()
        try await wait("Disconnected") { !fixture.decisions.isEmpty }
        #expect(fixture.decisions == [.cancel])
    }

    @Test(
        "Buttons are inactive for 0.75 s after the sheet appears",
        arguments: [
            HostKeyState.unknown,
            .changed(
                TrustedHostKey(
                    fingerprint: trusted, trustedAt: nil, file: "f", line: 1, isReplaceable: true)),
        ])
    func inputGuard(state: HostKeyState) async throws {
        #expect(InputGuard.delay == .milliseconds(750))
        let fixture = Fixture(request(state))
        let answer: HostKeyDecision = state == .unknown ? .trust : .cancel
        // Before anyone has started the guard.
        fixture.pressReturn()
        fixture.pressEscape()
        fixture.inputGuard.start()
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .milliseconds(749))
        try await fixture.settle()
        fixture.pressReturn()
        fixture.pressEscape()
        try await fixture.settle()
        #expect(!fixture.inputGuard.isOpen && fixture.decisions.isEmpty)
        fixture.clock.advance(by: .milliseconds(1))
        try await wait("Open") { fixture.inputGuard.isOpen }
        try await fixture.settle()
        fixture.pressReturn()
        try await wait("An answer") { !fixture.decisions.isEmpty }
        try await fixture.settle()
        #expect(fixture.decisions == [answer])
    }

    @Test("A new start closes the guard and counts from then")
    func restart() async throws {
        let clock = ManualClock()
        let inputGuard = InputGuard(clock: clock)
        inputGuard.start()
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(500))
        inputGuard.start()
        try await wait("A new wait") { clock.sleeps == [InputGuard.delay] }
        clock.advance(by: .milliseconds(500))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!inputGuard.isOpen)
        clock.advance(by: .milliseconds(250))
        try await wait("Open") { inputGuard.isOpen }
    }

    // MARK: - Certificates

    private static let fingerprint =
        "00 09 12 1B 24 2D 36 3F 48 51 5A 63 6C 75 7E 87 90 99 A2 AB B4 BD C6 CF D8 E1 EA F3 FC 05 0E 17"

    @Test("A certificate sheet shows host, port, fingerprint, name, issuer and dates", arguments: problems)
    func certificateContent(problem: CertificateProblem) {
        let content = content(certificate(problem))
        #expect(content.title.contains("\u{2068}web01.example.com\u{2069}"))
        #expect(
            content.leaf.map(\.value).prefix(4) == [
                "\u{2068}web01.example.com\u{2069}, port 990", Self.fingerprint,
                "“\u{2068}web01.example.com\u{2069}”", "“\u{2068}Example CA\u{2069}”",
            ])
        #expect(content.leaf.count == 6)
        #expect(content.leaf[4].value.contains("2026") && content.leaf[5].value.contains("2027"))
        #expect(content.canContinue)
        #expect((content.confirmation != nil) == (problem == .pinChanged))
        #expect((content.note?.contains("this connection only") == true) == (problem != .pinChanged))
    }

    @Test("Each problem has its own reason")
    func certificateReasons() {
        let bodies = problems.map { content(certificate($0)).body }
        #expect(Set(bodies).count == 4)
        #expect(bodies[0].contains("issued") && bodies[1].contains("another name"))
        #expect(bodies[2].contains("expired") && bodies[3].contains("intercepting"))
        #expect(content(certificate(.pinChanged)).title.contains("Has Changed"))
    }

    @Test("Names from a certificate are quoted, harmless and cut")
    func certificateEscaping() {
        let hostile = "a\r\n\u{07}\u{202E}\u{2028}\u{2069}b" + String(repeating: "x", count: 10_000)
        let content = content(
            certificate(.untrustedIssuer, host: hostile, chain: [summary(hostile, issuer: hostile)]))
        let values = content.leaf.map(\.value) + content.chain.flatMap { $0.rows.map(\.value) }
        for text in values + [content.title] {
            #expect(
                !text.unicodeScalars.contains {
                    CharacterSet.newlines.union(.controlCharacters).contains($0) && $0 != "\u{2068}"
                        && $0 != "\u{2069}"
                })
            #expect(text.unicodeScalars.count { $0 == "\u{2069}" } <= 1)
            #expect(text.utf8.count < 600)
        }
        #expect(content.leaf[2].value.hasPrefix("“\u{2068}a\\u{0D}\\u{0A}\\u{07}\\u{202E}"))
        #expect(content.leaf[2].value.hasSuffix("\u{2069}”"))
    }

    @Test("Return and Esc cancel a certificate sheet", arguments: problems, [true, false])
    func certificateDefault(problem: CertificateProblem, isReturn: Bool) async throws {
        let fixture = CertificateFixture(certificate(problem))
        try await fixture.open()
        if isReturn { fixture.panel.pressReturn() } else { fixture.panel.pressEscape() }
        try await wait("An answer") { !fixture.decisions.isEmpty }
        fixture.panel.pressReturn()
        fixture.panel.pressEscape()
        try fixture.elements.press(button: "Cancel")
        try await fixture.settle()
        #expect(fixture.decisions == [.cancel])
        #expect(!fixture.panel.isVisible && !fixture.panel.isKeyWindow)
    }

    @Test("Continue has no key equivalent, in either step", arguments: problems, [false, true])
    func certificateNoContinueKey(problem: CertificateProblem, confirming: Bool) async throws {
        let fixture = CertificateFixture(certificate(problem), confirming: confirming)
        try await fixture.open()
        fixture.pressOtherKeys()
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty)
        #expect(!fixture.elements.hasButton("Replace and Connect"))
    }

    @Test(
        "Nothing answers before the guard opens, then Continue accepts once",
        arguments: [CertificateProblem.untrustedIssuer, .hostNameMismatch, .notValidNow])
    func certificateContinue(problem: CertificateProblem) async throws {
        let fixture = CertificateFixture(certificate(problem))
        for title in ["Continue", "Cancel", "Show Certificate"] { try fixture.elements.press(button: title) }
        fixture.panel.pressReturn()
        fixture.panel.pressEscape()
        fixture.inputGuard.start()
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .milliseconds(749))
        try await fixture.settle()
        for title in ["Continue", "Cancel", "Show Certificate"] { try fixture.elements.press(button: title) }
        fixture.panel.pressReturn()
        fixture.panel.pressEscape()
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty && !fixture.elements.hasButton("Hide Certificate"))
        fixture.clock.advance(by: .milliseconds(1))
        try await wait("Open") { fixture.inputGuard.isOpen }
        try await fixture.settle()
        try fixture.elements.press(button: "Continue")
        try await wait("An answer") { !fixture.decisions.isEmpty }
        try fixture.elements.press(button: "Continue")
        try fixture.elements.press(button: "Cancel")
        try await fixture.settle()
        #expect(fixture.decisions == [.accept])
    }

    @Test("A changed certificate takes two clicks, and each waits for the guard")
    func certificateChangedContinue() async throws {
        let fixture = CertificateFixture(certificate(.pinChanged))
        #expect(!fixture.elements.hasButton("Continue"))
        try fixture.elements.press(button: "Continue…")
        try await fixture.settle()
        #expect(fixture.elements.hasButton("Continue…"))
        try await fixture.open()
        try fixture.elements.press(button: "Continue…")
        try await wait("The confirmation step") { fixture.elements.hasButton("Continue") }
        #expect(!fixture.inputGuard.isOpen)
        try await fixture.settle()
        try fixture.elements.press(button: "Continue")
        fixture.panel.pressReturn()
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty)
        try await fixture.pass()
        try fixture.elements.press(button: "Continue")
        try await wait("An answer") { !fixture.decisions.isEmpty }
        try fixture.elements.press(button: "Continue")
        try await fixture.settle()
        #expect(fixture.decisions == [.accept])
    }

    @Test("In the certificate confirmation step Return and Esc go back", arguments: [true, false])
    func certificateGoesBack(isReturn: Bool) async throws {
        let fixture = CertificateFixture(certificate(.pinChanged), confirming: true)
        try await fixture.open()
        if isReturn { fixture.panel.pressReturn() } else { fixture.panel.pressEscape() }
        try await wait("Back, and closed again") { !fixture.inputGuard.isOpen }
        try await fixture.settle()
        #expect(fixture.elements.hasButton("Continue…"))
        fixture.panel.pressReturn()
        fixture.panel.pressEscape()
        try await fixture.settle()
        #expect(fixture.decisions.isEmpty)
        try await fixture.pass()
        fixture.panel.pressReturn()
        try await wait("Cancelled") { !fixture.decisions.isEmpty }
        #expect(fixture.decisions == [.cancel])
    }

    @Test("A request with no certificate has no Continue", arguments: problems, [false, true])
    func certificateEmptyChain(problem: CertificateProblem, confirming: Bool) async throws {
        let request = certificate(problem, chain: [])
        #expect(!content(request).canContinue)
        let fixture = CertificateFixture(request, confirming: confirming)
        for title in ["Continue", "Continue…", "Show Certificate"] { #expect(!fixture.elements.hasButton(title)) }
        try await fixture.open()
        fixture.panel.pressReturn()
        try await wait("An answer") { !fixture.decisions.isEmpty }
        #expect(fixture.decisions == [.cancel])
    }

    @Test("VoiceOver reads the certificate, and Show Certificate says whether the details are open")
    func certificateElements() async throws {
        let chain = [summary(), summary("Example CA", issuer: "Example Root")]
        let fixture = CertificateFixture(certificate(.pinChanged, chain: chain))
        var texts = fixture.elements.texts
        for part in ["port 990", Self.fingerprint, "Example CA", "Warning", "Details hidden"] {
            #expect(texts.contains { $0.contains(part) }, "\(part)")
        }
        #expect(!texts.contains { $0.contains("Example Root") })
        try await fixture.open()
        try fixture.elements.press(button: "Show Certificate")
        try await wait("The details") { fixture.elements.hasButton("Hide Certificate") }
        texts = fixture.elements.texts
        for part in ["Example Root", "Certificate 2 of 2", "Details shown"] {
            #expect(texts.contains { $0.contains(part) }, "\(part)")
        }
        try fixture.elements.press(button: "Hide Certificate")
        try await wait("Closed") { fixture.elements.hasButton("Show Certificate") }
        #expect(fixture.decisions.isEmpty)
    }

    @Test("Long names and a long chain do not make the sheet higher than a screen", arguments: problems)
    func certificateHeight(problem: CertificateProblem) async throws {
        let long = String(repeating: "W", count: 10_000)
        let fixture = CertificateFixture(
            certificate(problem, host: long, chain: Array(repeating: summary(long, issuer: long), count: 10)))
        #expect(fixture.panel.frame.height < 760)
        try await fixture.open()
        try fixture.elements.press(button: "Show Certificate")
        try await wait("The details") { fixture.elements.hasButton("Hide Certificate") }
        try await fixture.settle()
        fixture.panel.layoutIfNeeded()
        #expect(fixture.panel.frame.height < 760)
        #expect(try #require(fixture.panel.contentView).fittingSize.height < 760)
    }
}
