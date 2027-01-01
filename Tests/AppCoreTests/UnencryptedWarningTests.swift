import ConnectionStore
import Credentials
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The library of a test, which counts and can hold back what the coordinator asks.
@MainActor private final class Acknowledgements: UnencryptedAcknowledgementStore {
    var library: ConnectionLibrary
    private(set) var reads = 0
    private(set) var writes: [ConnectionSpec] = []
    var fails = false
    /// A reader waits for as long as this is true.
    var isSlow = false

    init(_ library: ConnectionLibrary) { self.library = library }

    func hasAcknowledgedUnencrypted(_ spec: ConnectionSpec) async -> Bool {
        reads += 1
        while isSlow, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        return await library.hasAcknowledgedUnencrypted(spec)
    }

    func acknowledgeUnencrypted(acceptedFor spec: ConnectionSpec) async throws {
        writes.append(spec)
        if fails { throw CocoaError(.fileWriteNoPermission) }
        try await library.acknowledgeUnencrypted(acceptedFor: spec)
    }
}

/// The warning before a password travels in clear text (security.md section 7.4). The sheet is in
/// `Unit_App_UnencryptedSheet`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_UnencryptedWarning {
    private typealias Reply = CoordinatorFixture.Reply

    private let fixture = CoordinatorFixture()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "CleanerFilesTests-\(UUID())")
    private let store: Acknowledgements
    private let spec = Unit_App_UnencryptedWarning.ftp()
    private var coordinator: PromptCoordinator { fixture.coordinator }
    private var queue: PromptQueue { fixture.queue }

    init() throws {
        store = Acknowledgements(try ConnectionLibrary(directory: folder))
        fixture.coordinator.acknowledgements = store
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private static func ftp(_ protocol: ConnectionProtocol = .ftp) -> ConnectionSpec {
        var spec = ConnectionSpec(name: "Example", protocol: `protocol`, host: "example.org")
        spec.user = "demo"
        return spec
    }

    private static func anonymous() -> ConnectionSpec {
        var spec = ftp()
        var options = FTPOptions()
        options.anonymous = true
        spec.options = .ftp(options)
        return spec
    }

    // MARK: The steps

    private func warned(in window: WindowID? = nil) -> ConnectionSpec? {
        if case .request(.unencrypted(let spec, _)) = queue.prompt(in: window ?? fixture.window)?.content {
            spec
        } else {
            nil
        }
    }

    /// The warning shows, and the user answers.
    private func answerWarning(_ answer: PromptAnswer = .connectAnyway, about spec: ConnectionSpec? = nil) async throws
    {
        try await until { warned() != nil }
        #expect(warned() == spec ?? self.spec)
        queue.answer(try #require(queue.prompt(in: fixture.window)).id, with: answer)
    }

    /// The engine asks for the password, and the user accepts the warning. The Keychain then answers.
    private func login(_ spec: ConnectionSpec? = nil, warns: Bool) async throws {
        let spec = spec ?? self.spec
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        if warns { try await answerWarning(about: spec) }
        #expect(await reply.value == .secret("stored"))
        #expect(queue.waiting.isEmpty)
        fixture.report(spec, .connected)
    }

    // MARK: - The order

    @Test("The warning comes first, then the Keychain is read, then the password sheet shows")
    func order() async throws {
        try await store.library.save(spec)
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        try await until { warned() != nil }
        #expect(fixture.keychain.calls.isEmpty && queue.waiting.count == 1)
        try await answerWarning()
        let question = try await fixture.waitForQuestion()
        #expect(question.note == nil && question.offersRemember && fixture.reads == 1)
        try fixture.type("typed", remember: true)
        #expect(await reply.value == .secret("typed"))
        #expect(store.writes == [spec])
    }

    @Test("A stored password is not read before Connect Anyway")
    func storedPassword() async throws {
        try await store.library.save(spec)
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        try await until { warned() != nil }
        try await fixture.engine.settle()
        #expect(fixture.reads == 0)
        try await answerWarning()
        #expect(await reply.value == .secret("stored"))
        #expect(fixture.reads == 1)
    }

    @Test("A password that the server refuses is asked for again without the warning")
    func rejected() async throws {
        // Not saved in the library, so only the attempt knows what was accepted.
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let first = fixture.ask(.password, spec)
        try await answerWarning()
        #expect(await first.value == .secret("stored"))
        #expect(try await fixture.answer(.password, spec, with: "typed").note == .rejected)
    }

    // MARK: - No answer

    enum Refusal: CaseIterable { case cancel, timeOut, void }

    @Test("Cancel, a time-out and a void question send no password and store nothing", arguments: Refusal.allCases)
    func refused(_ refusal: Refusal) async throws {
        try await store.library.save(spec)
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec, origin: refusal == .timeOut ? .background : nil)
        let reply = fixture.ask(.password, spec)
        try await until { !queue.waiting.isEmpty }
        switch refusal {
        case .cancel: try await answerWarning(.cancel)
        case .timeOut:
            await fixture.clock.waitForSleeper()
            fixture.clock.advance(by: .seconds(120))
        case .void: reply.cancel()
        }
        #expect(await reply.value == .cancelled)
        #expect(fixture.keychain.calls.isEmpty && store.writes.isEmpty && queue.waiting.isEmpty)
        #expect(await store.library.hasAcknowledgedUnencrypted(spec) == false)
        #expect(coordinator.needsAttention(spec.id) == (refusal == .timeOut))

        // Nor does it count for the next question of the same attempt.
        let next = fixture.ask(.password, spec)
        try await until { !queue.waiting.isEmpty }
        queue.answer(queue.waiting[0].id, with: .cancel)
        #expect(await next.value == .cancelled)
        #expect(fixture.keychain.calls.isEmpty)
    }

    enum End: CaseIterable { case disconnected, newAttempt, otherAddress, newAttemptToOtherAddress }

    @Test("Connect Anyway for a login that is over sends no password and stores nothing", arguments: End.allCases)
    func loginOver(_ end: End) async throws {
        try await store.library.save(spec)
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        try await until { warned() != nil }
        switch end {
        case .disconnected: fixture.report(spec, .disconnected(.failed(.timedOut)))
        case .newAttempt: fixture.report(spec, .reconnecting(attempt: 1))
        case .otherAddress, .newAttemptToOtherAddress:
            var new = spec
            new.host = "example.net"
            Task { try? await coordinator.connect(new, isSaved: true, origin: .window(fixture.window)) }
            _ = try await fixture.engine.next(.connect(new, certificatePin: nil))
            if end == .newAttemptToOtherAddress { fixture.report(new, .disconnected(.requested), .connecting) }
        }
        try await answerWarning()
        #expect(await reply.value == .cancelled)
        #expect(fixture.keychain.calls.isEmpty && store.writes.isEmpty)
    }

    @Test("A login that ends while the store is read gets no password")
    func overWhileReading() async throws {
        try await store.library.save(spec)
        try await store.library.acknowledgeUnencrypted(acceptedFor: spec)
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        store.isSlow = true
        let reply = fixture.ask(.password, spec)
        try await until { store.reads == 1 }
        fixture.report(spec, .reconnecting(attempt: 1))
        store.isSlow = false
        #expect(await reply.value == .cancelled)
        #expect(fixture.keychain.calls.isEmpty && queue.waiting.isEmpty)
    }

    // MARK: - Once for a saved connection

    @Test("A saved connection asks once, also after a restart")
    func once() async throws {
        try await store.library.save(spec)
        try await login(warns: true)
        try await login(warns: false)
        fixture.report(spec, .reconnecting(attempt: 1))
        #expect(await fixture.ask(.password, spec).value == .secret("stored"))

        store.library = try ConnectionLibrary(directory: folder)
        let restarted = CoordinatorFixture()
        restarted.coordinator.acknowledgements = store
        try await restarted.keep("stored", for: spec)
        try await restarted.connect(spec)
        #expect(await restarted.ask(.password, spec).value == .secret("stored"))
        #expect(store.writes == [spec])
    }

    @Test("Another protocol, host or port asks again")
    func otherAddress() async throws {
        let edits: [(inout ConnectionSpec) -> Void] = [
            { $0.host = "example.net" }, { $0.port = 2121 }, { $0.protocol = .ftpsExplicit },
        ]
        for edit in edits {
            let original = Self.ftp()
            try await store.library.save(original)
            try await login(original, warns: true)
            var edited = original
            edit(&edited)
            try await store.library.save(edited)
            if edited.protocol != .ftp {
                // Back to the one that was accepted: that has been forgotten.
                edited = original
                try await store.library.save(edited)
            }
            try await login(edited, warns: true)
        }
    }

    @Test("Another name or user does not ask again")
    func otherName() async throws {
        try await store.library.save(spec)
        try await login(warns: true)
        var edited = spec
        edited.name = "Another name"
        edited.user = "other"
        try await store.library.save(edited)
        try await login(edited, warns: false)
    }

    @Test("What was accepted for one address does not count for another that was saved in the meantime")
    func savedInTheMeantime() async throws {
        try await store.library.save(spec)
        try await fixture.keep("stored", for: spec)
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        try await until { warned() != nil }
        var moved = spec
        moved.host = "example.net"
        try await store.library.save(moved)
        try await answerWarning()
        // The password goes to the address of the warning.
        #expect(await reply.value == .secret("stored"))
        #expect(store.writes == [spec])
        #expect(await store.library.hasAcknowledgedUnencrypted(moved) == false)

        // And the other way round.
        try await store.library.acknowledgeUnencrypted(acceptedFor: moved)
        fixture.report(spec, .connected)
        try await fixture.connect(spec)
        let next = fixture.ask(.password, spec)
        try await answerWarning(.cancel)
        #expect(await next.value == .cancelled)
        #expect(await store.library.hasAcknowledgedUnencrypted(moved))
    }

    @Test("A store that fails stops nothing, and the user is asked at the next connect")
    func storeFails() async throws {
        try await store.library.save(spec)
        store.fails = true
        try await login(warns: true)
        try await login(warns: true)
        #expect(store.writes.count == 2)
    }

    // MARK: - Every time for the others

    @Test("An ad-hoc connection asks at every connect, and nothing is read or stored")
    func adHoc() async throws {
        // Even if one with this identity is saved and accepted.
        try await store.library.save(spec)
        try await store.library.acknowledgeUnencrypted(acceptedFor: spec)
        for _ in 1...2 {
            try await fixture.connect(spec, isSaved: false)
            let reply = fixture.ask(.password, spec)
            try await answerWarning()
            _ = try await fixture.waitForQuestion()
            try fixture.type("typed", remember: false)
            #expect(await reply.value == .secret("typed"))
            fixture.report(spec, .connected)
        }
        #expect(store.reads == 0 && store.writes.isEmpty && fixture.keychain.calls.isEmpty)
    }

    @Test("Test Connection asks every time, also for a connection that is saved and accepted")
    func testConnection() async throws {
        try await store.library.save(spec)
        try await store.library.acknowledgeUnencrypted(acceptedFor: spec)
        let model = ConnectionTestModel(coordinator: coordinator, clock: ManualClock())
        func copies() -> [ConnectionSpec] {
            fixture.engine.requests.compactMap { if case .connect(let spec, _) = $0 { spec } else { nil } }
        }
        for count in 1...2 {
            model.start(spec)
            try await until { copies().count == count }
            let copy = copies()[count - 1]
            fixture.report(copy, .connecting)
            let reply = fixture.ask(.password, copy)
            try await until { model.question != nil }
            #expect(model.question?.content == .request(.unencrypted(copy, isSaved: false)) && warned() == nil)
            model.answer(try #require(model.question).id, with: .connectAnyway)
            try await until { if case .request(.credential) = model.question?.content { true } else { false } }
            model.cancel()
            #expect(await reply.value == .cancelled)
        }
        #expect(store.reads == 0 && store.writes.isEmpty && fixture.keychain.calls.isEmpty)
    }

    // MARK: - What is stored

    @Test("An export has no trace of it, and a duplicate asks again")
    func exportAndDuplicate() async throws {
        try await store.library.save(spec)
        let before = try await store.library.exportData()
        try await login(warns: true)
        #expect(await store.library.hasAcknowledgedUnencrypted(spec))
        let export = try await store.library.exportData()
        #expect(export == before)
        #expect(!String(decoding: export, as: UTF8.self).lowercased().contains("acknowledged"))
        try await login(store.library.duplicate(spec.id), warns: true)
    }

    // MARK: - Who is not asked

    @Test(
        "A connection with encryption never asks", arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit, .sftp])
    func encrypted(_ protocol: ConnectionProtocol) async throws {
        try await login(Self.ftp(`protocol`), warns: false)
        #expect(store.reads == 0 && store.writes.isEmpty)
    }

    @Test("An anonymous login never asks, and a server that wants a password all the same gets none")
    func anonymousLogin() async throws {
        let spec = Self.anonymous()
        try await store.library.save(spec)
        // Of the same connection, from before it was anonymous.
        var named = spec
        named.options = .ftp(FTPOptions())
        try await fixture.keep("stored", for: named)
        #expect(spec.isUnencrypted && named.passwordReference != nil && spec.passwordReference == nil)
        try await fixture.connect(spec)
        #expect(await fixture.ask(.password, spec).value == .cancelled)
        #expect(queue.waiting.isEmpty && fixture.keychain.calls.isEmpty && store.reads == 0)
        #expect(coordinator.connection(spec.id)?.isUnencrypted == true)
    }
}
