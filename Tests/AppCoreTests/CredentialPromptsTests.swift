import Credentials
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Security
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The coordinator with two windows, an engine whose answers and events the test writes, and a Keychain in memory.
@MainActor
final class CoordinatorFixture {
    /// The secret as text, so that the test does not hold the `Secret`. All are made up here.
    enum Reply: Equatable {
        case secret(String)
        case cancelled
    }

    let engine = JobEngineDouble()
    let keychain = InMemoryKeychain()
    let clock = ManualClock()
    let store: CredentialStore
    let queue: PromptQueue
    let connections = ConnectionStates()
    let coordinator: PromptCoordinator
    let router: EngineEventRouter
    let window = WindowID()
    let other = WindowID()
    /// One value for each secret of `type` that has been overwritten.
    let erased = Recorder<String>()

    init() {
        store = CredentialStore(keychain: keychain)
        queue = PromptQueue(clock: clock)
        coordinator = PromptCoordinator(prompts: queue, connections: connections, credentials: store)
        coordinator.send = engine.engine.send
        router = EngineEventRouter(connections: connections) { [] }
        queue.windowOpened(window)
        queue.windowOpened(other)
    }

    // MARK: The engine

    func report(_ spec: ConnectionSpec, _ states: ConnectionState...) {
        for state in states {
            router.receive(
                .event(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: state))))
        }
    }

    /// The engine has the `connect` and has reported `connecting`. It is not answered.
    @discardableResult
    func connect(
        _ spec: ConnectionSpec, isSaved: Bool = true, origin: PromptOrigin? = nil
    ) async throws -> JobEngineDouble.Call {
        Task { try? await coordinator.connect(spec, isSaved: isSaved, origin: origin ?? .window(window)) }
        let call = try await engine.next(.connect(spec, certificatePin: nil))
        report(spec, .connecting)
        return call
    }

    func ask(
        _ kind: CredentialKind, _ spec: ConnectionSpec, prompt: String = "Password:"
    ) -> Task<Reply, Never> {
        let request = CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: prompt)
        return Task.immediate { [coordinator] in
            switch await coordinator.needCredential(request) {
            case .secret(let secret): .secret(secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) })
            case .cancelled: .cancelled
            }
        }
    }

    // MARK: The user

    func question(in window: WindowID? = nil) -> CredentialQuestion? {
        if case .request(.credential(let question)) = queue.prompt(in: window ?? self.window)?.content {
            question
        } else {
            nil
        }
    }

    func waitForQuestion(in window: WindowID? = nil) async throws -> CredentialQuestion {
        try await until { question(in: window) != nil }
        return try #require(question(in: window))
    }

    /// The sheet for S3 with a session token.
    func type(_ text: String, token: String, remember: Bool) throws {
        let secret = Secret(bytes: text.utf8) { [erased] _ in erased.append(text) }
        let token = Secret(bytes: token.utf8) { [erased] _ in erased.append(token) }
        queue.answer(
            try #require(queue.prompt(in: window)).id, with: .keys(secret, sessionToken: token, remember: remember))
    }

    func type(_ text: String, remember: Bool, in window: WindowID? = nil) throws {
        let secret = Secret(bytes: text.utf8) { [erased] _ in erased.append(text) }
        queue.answer(
            try #require(queue.prompt(in: window ?? self.window)).id, with: .credential(secret, remember: remember))
    }

    /// The whole question: it is asked, it shows, and this is typed.
    @discardableResult
    func answer(
        _ kind: CredentialKind, _ spec: ConnectionSpec, prompt: String = "Password:", with text: String,
        remember: Bool = true
    ) async throws -> CredentialQuestion {
        let reply = ask(kind, spec, prompt: prompt)
        let question = try await waitForQuestion()
        try type(text, remember: remember)
        #expect(await reply.value == .secret(text))
        return question
    }

    // MARK: The Keychain

    func keep(_ text: String, for spec: ConnectionSpec) async throws {
        try await keep(
            text, for: #require(spec.credentialReference(for: CredentialRequest(kind: .password, spec, ""))))
    }

    func keep(_ text: String, forKey path: String) async throws {
        try await keep(text, for: .keyPassphrase(path: path))
    }

    private func keep(_ text: String, for reference: CredentialReference) async throws {
        try await store.save(Secret(bytes: text.utf8), for: reference, name: "Example")
        _ = keychain.takeCalls()
    }

    var stored: [String] {
        keychain.items.map { String(decoding: $0[kSecValueData as String] as? Data ?? Data(), as: UTF8.self) }
    }

    /// `stored`, once whatever is under way has arrived.
    func settledItems() async throws -> [String] {
        try await engine.settle()
        return stored
    }

    var reads: Int { keychain.calls.count { $0.kind == .read } }
}

extension CredentialRequest {
    fileprivate init(kind: CredentialKind, _ spec: ConnectionSpec, _ prompt: String) {
        self.init(kind: kind, fileSystem: .connection(spec.id), prompt: prompt)
    }
}

func sftp(_ authentication: SSHAuthentication = .password, host: String = "example.org") -> ConnectionSpec {
    var spec = ConnectionSpec(name: "Example", protocol: .sftp, host: host)
    spec.user = "demo"
    var options = SFTPOptions()
    options.ssh.authentication = authentication
    spec.options = .sftp(options)
    return spec
}

private func passphrasePrompt(_ path: String) -> String { "Enter passphrase for key '\(path)': " }

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_CredentialPrompts {
    private let fixture = CoordinatorFixture()
    private var window: WindowID { fixture.window }
    private let spec = sftp()

    // MARK: - Who may ask

    @Test("A connection that the app did not connect, or that is disconnected, gets cancel without a look anywhere")
    func strangers() async throws {
        let unknown = sftp()
        try await fixture.keep("stored", for: unknown)
        #expect(await fixture.ask(.password, unknown).value == .cancelled)
        // The state alone is not enough.
        fixture.connections.add(unknown.id)
        #expect(await fixture.ask(.password, unknown).value == .cancelled)

        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        fixture.report(spec, .disconnected(.idle))
        #expect(await fixture.ask(.password, spec).value == .cancelled)
        #expect(fixture.keychain.calls.isEmpty && !fixture.coordinator.needsAttention)
        #expect(fixture.queue.waiting.isEmpty)
    }

    @Test(
        "The password of an archive has no sheet yet, and no archive gets a secret of a connection",
        arguments: [CredentialKind.s3SecretKey, .s3SessionToken, .archivePassword])
    func otherKinds(_ kind: CredentialKind) async throws {
        try await fixture.connect(spec)
        if kind == .archivePassword {
            #expect(await fixture.ask(kind, spec).value == .cancelled)
        }
        let archive = FileSystemID.archive(container: Location(fileSystem: .connection(spec.id), path: .root))
        let request = CredentialRequest(kind: kind, fileSystem: archive, prompt: "")
        guard case .cancelled = await fixture.coordinator.needCredential(request) else {
            Issue.record("A secret for an archive")
            return
        }
        #expect(fixture.keychain.calls.isEmpty && fixture.queue.waiting.isEmpty)
    }

    // MARK: - The Keychain

    @Test("The Keychain answers once in an attempt, and the second request shows the sheet")
    func onceForEachAttempt() async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        #expect(fixture.queue.waiting.isEmpty)

        let question = try await fixture.answer(.password, spec, with: "typed")
        #expect(question.note == .rejected && question.offersRemember && question.connection == spec)
        #expect(fixture.reads == 1)
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["typed"] }
    }

    /// A WebDAV server can let everybody read and want a login only for changes (protocols.md section 8.2). A secret
    /// is stored only when it has led to a connection, so one typed then could never be.
    @Test("After the login the Keychain may answer once, and the sheet offers no Remember")
    func afterTheLogin() async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        fixture.report(spec, .connected)
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        // It waits for Review, as any question of work in the background.
        let reply = fixture.ask(.password, spec)
        try await until { !fixture.queue.background.isEmpty }
        fixture.queue.review(try #require(fixture.queue.background.first).id, in: window)
        let question = try await fixture.waitForQuestion()
        #expect(question.note == .rejected && !question.offersRemember)
        try fixture.type("typed", remember: true)
        #expect(await reply.value == .secret("typed"))
        #expect(try await fixture.settledItems() == ["stored"])
    }

    @Test("A new attempt may use the Keychain again", arguments: [true, false])
    func newAttempt(isExplicit: Bool) async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        for number in 1...3 {
            #expect(await fixture.ask(.password, spec).value == .secret("stored"))
            #expect(fixture.reads == number)
            if isExplicit {
                fixture.report(spec, .connected)
                try await fixture.connect(spec)
            } else {
                fixture.report(spec, .reconnecting(attempt: number))
            }
        }
    }

    /// From the other window. The engine has it and has reported nothing.
    private func connectAgain() async throws -> JobEngineDouble.Call {
        Task { try? await fixture.coordinator.connect(spec, isSaved: true, origin: .window(fixture.other)) }
        return try await fixture.engine.next(.connect(spec, certificatePin: nil))
    }

    @Test("A second connect during an attempt does not let the Keychain answer again, and takes over the questions")
    func connectAgainSameAttempt() async throws {
        try await fixture.keep("stored", for: spec)
        let first = try await fixture.connect(spec)
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        let second = try await connectAgain()

        let reply = fixture.ask(.password, spec)
        let question = try await fixture.waitForQuestion(in: fixture.other)
        #expect(question.note == .rejected && question.offersRemember && fixture.reads == 1)
        // The end of the first one changes nothing for the second.
        first.fail(.cancelled)
        try await fixture.engine.settle()
        try fixture.type("typed", remember: true, in: fixture.other)
        #expect(await reply.value == .secret("typed"))
        #expect(fixture.connections.states == [spec.id: .connecting])
        fixture.report(spec, .connected)
        second.reply(.done)
        try await until { fixture.stored == ["typed"] }
    }

    @Test("If the engine begins anew for the second connect, so does the count, and what was typed goes")
    func connectAgainNewAttempt() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed")
        _ = try await connectAgain()
        #expect(fixture.erased.values.isEmpty)
        fixture.report(spec, .disconnected(.requested), .connecting)
        #expect(fixture.erased.values == ["typed"])

        let reply = fixture.ask(.password, spec)
        let question = try await fixture.waitForQuestion(in: fixture.other)
        #expect(question.note == nil && fixture.reads == 2)
        try fixture.type("other", remember: false, in: fixture.other)
        #expect(await reply.value == .secret("other"))
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == [])
    }

    @Test("A question of the old login gets no secret of the new address", arguments: [true, false])
    func otherAddress(isConnected: Bool) async throws {
        let old = sftp()
        try await fixture.connect(old)
        if isConnected { fixture.report(old, .connected) }
        var new = old
        new.host = "example.net"
        try await fixture.keep("made up", for: new)
        Task { try? await fixture.coordinator.connect(new, isSaved: true, origin: .window(fixture.window)) }
        _ = try await fixture.engine.next(.connect(new, certificatePin: nil))

        #expect(await fixture.ask(.password, old).value == .cancelled)
        #expect(fixture.question() == nil)
        fixture.report(new, .disconnected(.requested), .connecting)
        #expect(await fixture.ask(.password, new).value == .secret("made up"))
    }

    @Test("A new name alone ends no login, so its questions are still answered")
    func otherName() async throws {
        let old = sftp()
        try await fixture.connect(old)
        var new = old
        new.name = "Another name"
        try await fixture.keep("made up", for: new)
        Task { try? await fixture.coordinator.connect(new, isSaved: true, origin: .window(fixture.window)) }
        _ = try await fixture.engine.next(.connect(new, certificatePin: nil))
        #expect(await fixture.ask(.password, new).value == .secret("made up"))
    }

    @Test("The same state again is no new attempt")
    func sameState() async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        fixture.report(spec, .connecting)
        let reply = fixture.ask(.password, spec)
        fixture.report(spec, .connecting)
        #expect(try await fixture.waitForQuestion().note == .rejected)
        fixture.queue.cancelAll()
        #expect(await reply.value == .cancelled)
    }

    @Test("Each kind has one answer of its own, and a second key has none")
    func kinds() async throws {
        let paths = ["/keys/one", "/keys/two"]
        for path in paths { try await fixture.keep("of \(path)", forKey: path) }
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let first = fixture.ask(.keyPassphrase, spec, prompt: passphrasePrompt(paths[0]))
        #expect(await first.value == .secret("of /keys/one"))
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        let question = try await fixture.answer(
            .keyPassphrase, spec, prompt: passphrasePrompt(paths[1]), with: "typed")
        #expect(question.note == nil && question.request.keyPath == "/keys/two" && question.offersRemember)
        #expect(fixture.reads == 2, "What may not be used is not read either")
    }

    @Test("A Keychain that fails shows the sheet as if nothing were stored")
    func missingEntitlement() async throws {
        fixture.keychain.setFixedStatus(errSecMissingEntitlement)
        try await fixture.connect(spec)
        let question = try await fixture.answer(.password, spec, with: "typed")
        #expect(question.note == nil && question.offersRemember)
        fixture.report(spec, .connected)
        try await until { fixture.keychain.calls.contains { $0.kind == .add } }
        try await until { fixture.erased.values == ["typed"] }
        #expect(fixture.connections.states == [spec.id: .connected] && !fixture.coordinator.needsAttention)
    }

    @Test("A secret for another address is not used, and the sheet says so")
    func endpointChanged() async throws {
        try await fixture.keep("stored", for: spec)
        var moved = spec
        moved.host = "example.com"
        try await fixture.connect(moved)
        #expect(try await fixture.answer(.password, moved, with: "typed").note == .endpointChanged)
        #expect(try await fixture.answer(.password, moved, with: "typed").note == .rejected)
    }

    @Test("A question that is void when the Keychain answers gets no secret")
    func voidDuringLookup() async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let cancelled = fixture.ask(.password, spec)
        cancelled.cancel()
        #expect(await cancelled.value == .cancelled)

        fixture.report(spec, .reconnecting(attempt: 1))
        let old = fixture.ask(.password, spec)
        fixture.report(spec, .reconnecting(attempt: 2))
        #expect(await old.value == .cancelled)
        #expect(fixture.queue.waiting.isEmpty)
    }

    // MARK: - Without Remember

    @Test("A one-time code is never looked up, never rejected and never offers Remember")
    func oneTimeCode() async throws {
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        for _ in 1...2 {
            let question = try await fixture.answer(.oneTimeCode, spec, prompt: "Code:", with: "123456")
            #expect(!question.offersRemember && question.note == nil && question.request.prompt == "Code:")
        }
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == ["stored"])
        #expect(fixture.keychain.calls.isEmpty)
        #expect(fixture.erased.values == ["123456", "123456"])
    }

    enum Unstored: CaseIterable { case adHoc, askEachTime, noReference, otherPassphrase }

    @Test("Without a place to store it, no secret is looked up and Remember is hidden", arguments: Unstored.allCases)
    func hidden(_ reason: Unstored) async throws {
        let spec =
            switch reason {
            case .askEachTime: sftp(.askEachTime)
            case .noReference: sftp(host: "a|b")
            case .adHoc, .otherPassphrase: sftp()
            }
        try await fixture.connect(spec, isSaved: reason != .adHoc)
        let kind = reason == .otherPassphrase ? CredentialKind.keyPassphrase : .password
        // One character more than the prompt of ssh.
        let question = try await fixture.answer(
            kind, spec, prompt: passphrasePrompt("/keys/one") + " ", with: "typed")
        #expect(!question.offersRemember && question.request.keyPath == nil && question.note == nil)
        // Not even when the sheet says so.
        #expect(fixture.erased.values == ["typed"])
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == [])
        #expect(fixture.keychain.calls.isEmpty)
    }

    @Test("Ask Each Time also counts for the passphrase of a key")
    func askEachTimeForKeys() async throws {
        let spec = sftp(.askEachTime)
        try await fixture.keep("stored", forKey: "/keys/one")
        try await fixture.connect(spec)
        let question = try await fixture.answer(
            .keyPassphrase, spec, prompt: passphrasePrompt("/keys/one"), with: "typed")
        #expect(!question.offersRemember && question.request.keyPath == "/keys/one")
        #expect(fixture.keychain.calls.isEmpty)
    }

    @Test(
        "The path of a key comes only from the exact prompt of ssh",
        arguments: [
            ("Enter passphrase for key '/a b/it's': ", "/a b/it's"), ("Enter passphrase for key '': ", nil),
            ("Enter passphrase for key '/a':", nil), (" Enter passphrase for key '/a': ", nil),
            ("Enter passphrase for key \"/a\": ", nil), ("Enter passphrase for key ': ", nil),
            ("Enter passphrase for key '\u{301}a': ", "\u{301}a"),
        ])
    func keyPath(_ prompt: String, _ path: String?) {
        let request = CredentialRequest(kind: .keyPassphrase, spec, prompt)
        #expect(request.keyPath == path)
        #expect(CredentialRequest(kind: .password, spec, prompt).keyPath == nil)
    }

    // MARK: - Remember

    @Test("A secret is stored only after the connection is connected, and then released")
    func storedAfterConnected() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed")
        #expect(try await fixture.settledItems() == [])
        #expect(fixture.erased.values.isEmpty)
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["typed"] && fixture.erased.values == ["typed"] }
        let item = try #require(fixture.keychain.items.first)
        #expect(item[kSecAttrLabel as String] as? String == "CleanerFiles: Example")
        #expect(item[kSecAttrAccount as String] as? String == spec.id.uuidString)

        fixture.report(spec, .connected)
        _ = try await fixture.settledItems()
        let adds = fixture.keychain.calls.filter { $0.kind == .add }
        #expect(adds.count == 1)
        #expect(adds.allSatisfy { $0.dictionary[kSecAttrSynchronizable as String] as? Bool == false })
    }

    @Test("Without the tick nothing is held or stored")
    func notRemembered() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed", remember: false)
        #expect(fixture.erased.values == ["typed"])
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == [])
    }

    enum End: CaseIterable { case disconnected, newAttempt, engineGone, disconnect, connectFails }

    @Test("A secret that never led to a connection is released and not stored", arguments: End.allCases)
    func failure(_ end: End) async throws {
        let call = try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed")
        #expect(fixture.erased.values.isEmpty)
        switch end {
        case .disconnected: fixture.report(spec, .disconnected(.failed(.timedOut)))
        case .newAttempt: fixture.report(spec, .reconnecting(attempt: 1))
        case .engineGone: fixture.router.receive(.status(.interrupted))
        case .disconnect:
            Task { try? await fixture.coordinator.disconnect(spec.id) }
            try await fixture.engine.next(.disconnect(spec.id)).reply(.done)
        case .connectFails: call.fail(.timedOut)
        }
        try await until { fixture.erased.values == ["typed"] }
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == [])
    }

    @Test("Cancel in a later sheet releases what was typed before")
    func cancelLater() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed")
        let reply = fixture.ask(.oneTimeCode, spec)
        #expect(fixture.erased.values.isEmpty)
        fixture.queue.answer(try #require(fixture.queue.prompt(in: window)).id, with: .cancel)
        #expect(await reply.value == .cancelled)
        #expect(fixture.erased.values == ["typed"])
    }

    @Test("So does a later question that becomes void")
    func voidLater() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "typed")
        let reply = fixture.ask(.oneTimeCode, spec)
        reply.cancel()
        #expect(await reply.value == .cancelled)
        #expect(fixture.erased.values == ["typed"])
    }

    @Test("A secret that was rejected is never stored, only the one that was typed after it")
    func rejected() async throws {
        try await fixture.connect(spec)
        try await fixture.answer(.password, spec, with: "wrong")
        #expect(try await fixture.answer(.password, spec, with: "right").note == .rejected)
        #expect(fixture.erased.values == ["wrong"])
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["right"] }
    }

    struct Later: Sendable {
        var first = CredentialKind.keyPassphrase
        let kind: CredentialKind
        let prompt: String
    }

    @Test(
        "A later password or passphrase releases the one before, because ssh may have given up on it",
        arguments: [
            Later(kind: .password, prompt: "Password:"),
            Later(kind: .keyPassphrase, prompt: passphrasePrompt("/keys/two")),
            Later(first: .password, kind: .keyPassphrase, prompt: passphrasePrompt("/keys/two")),
        ])
    func givenUp(_ later: Later) async throws {
        try await fixture.connect(spec)
        try await fixture.answer(later.first, spec, prompt: passphrasePrompt("/keys/one"), with: "first")
        try await fixture.answer(later.kind, spec, prompt: later.prompt, with: "second", remember: false)
        #expect(fixture.erased.values == ["first", "second"])
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == [])
        #expect(!fixture.keychain.calls.contains { $0.kind == .add })
    }

    @Test("A code after a password or passphrase does not", arguments: [CredentialKind.password, .keyPassphrase])
    func codeAfterwards(_ kind: CredentialKind) async throws {
        try await fixture.connect(spec)
        try await fixture.answer(kind, spec, prompt: passphrasePrompt("/keys/one"), with: "typed")
        try await fixture.answer(.oneTimeCode, spec, with: "123456")
        #expect(fixture.erased.values == ["123456"])
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["typed"] }
        #expect(try await fixture.settledItems() == ["typed"])
        #expect(fixture.keychain.calls.count { $0.kind == .add } == 1)
        let label = kind == .password ? "CleanerFiles: Example" : "CleanerFiles: one"
        #expect(fixture.keychain.items.first?[kSecAttrLabel as String] as? String == label)
    }

    @Test("The third request for one secret has no Remember, and the Keychain counts", arguments: [true, false])
    func thirdRequest(isStored: Bool) async throws {
        if isStored { try await fixture.keep("stored", for: spec) }
        try await fixture.connect(spec)
        if isStored {
            #expect(await fixture.ask(.password, spec).value == .secret("stored"))
        } else {
            #expect(try await fixture.answer(.password, spec, with: "one").offersRemember)
        }
        #expect(try await fixture.answer(.password, spec, with: "two").offersRemember)
        let third = try await fixture.answer(.password, spec, with: "three")
        #expect(!third.offersRemember && third.note == .rejected)
        fixture.report(spec, .connected)
        #expect(try await fixture.settledItems() == (isStored ? ["stored"] : []))
        #expect(!fixture.keychain.calls.contains { $0.kind == .add })
        #expect(fixture.erased.values.contains("three"))
    }

    // MARK: - S3

    private static func bucket(sessionToken: Bool = false) -> ConnectionSpec {
        var spec = ConnectionSpec(name: "Garage", protocol: .s3, host: "127.0.0.1")
        spec.user = "GKEXAMPLEKEYID"
        var s3 = S3Options()
        s3.provider = .generic
        s3.endpoint = "https://127.0.0.1:9001"
        s3.useSessionToken = sessionToken
        spec.options = .s3(s3)
        return spec
    }

    @Test("The secret key is bound to the endpoint's host and port and the access key ID")
    func s3Binding() throws {
        let spec = Self.bucket()
        let reference = try #require(
            spec.credentialReference(
                for: CredentialRequest(kind: .s3SecretKey, fileSystem: .connection(spec.id), prompt: "")))
        #expect(reference.binding == Data("v1|s3|127.0.0.1|9001|GKEXAMPLEKEYID".utf8))
        #expect(reference.service == .s3Secret)
        var amazon = spec
        amazon.options = .s3(S3Options())
        #expect(
            amazon.accountReference?.binding == Data("v1|s3|s3.us-east-1.amazonaws.com|443|GKEXAMPLEKEYID".utf8))
        #expect(
            sftp().credentialReference(
                for: CredentialRequest(kind: .s3SecretKey, fileSystem: .connection(spec.id), prompt: "")) == nil)
    }

    @Test("The secret key comes from the Keychain once, and a typed one is stored after the connection is connected")
    func s3SecretKey() async throws {
        let spec = Self.bucket()
        try await fixture.connect(spec)
        let question = try await fixture.answer(.s3SecretKey, spec, prompt: "GKEXAMPLEKEYID", with: "typed-secret")
        #expect(question.offersRemember && !question.asksSessionToken)
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["typed-secret"] }

        try await fixture.connect(spec)
        #expect(await fixture.ask(.s3SecretKey, spec).value == .secret("typed-secret"))
    }

    @Test("The session token is typed with the secret key, answers the next request and is never stored")
    func s3SessionToken() async throws {
        let spec = Self.bucket(sessionToken: true)
        try await fixture.connect(spec)
        let secret = fixture.ask(.s3SecretKey, spec, prompt: "GKEXAMPLEKEYID")
        let question = try await fixture.waitForQuestion()
        #expect(question.asksSessionToken && question.offersRemember)
        // Without the token the sheet's answer does not fit.
        try fixture.type("typed-secret", token: "typed-token", remember: true)
        #expect(await secret.value == .secret("typed-secret"))
        #expect(await fixture.ask(.s3SessionToken, spec).value == .secret("typed-token"))
        fixture.report(spec, .connected)
        try await until { fixture.stored == ["typed-secret"] }
        #expect(try await fixture.settledItems() == ["typed-secret"])
        try await until { fixture.erased.values.contains("typed-token") }

        // With the key from the Keychain, the token is asked for alone, and never offers Remember.
        try await fixture.connect(spec)
        #expect(await fixture.ask(.s3SecretKey, spec).value == .secret("typed-secret"))
        let token = fixture.ask(.s3SessionToken, spec, prompt: "GKEXAMPLEKEYID")
        let alone = try await fixture.waitForQuestion()
        #expect(alone.request.kind == .s3SessionToken && !alone.offersRemember && !alone.asksSessionToken)
        try fixture.type("second-token", remember: true)
        #expect(await token.value == .secret("second-token"))
        #expect(try await fixture.settledItems() == ["typed-secret"])
    }

    @Test("An answer without the token, when it is asked for, is a cancel")
    func s3AnswerWithoutToken() async throws {
        let spec = Self.bucket(sessionToken: true)
        try await fixture.connect(spec)
        let secret = fixture.ask(.s3SecretKey, spec)
        _ = try await fixture.waitForQuestion()
        try fixture.type("typed-secret", remember: true)
        #expect(await secret.value == .cancelled)
    }
}
