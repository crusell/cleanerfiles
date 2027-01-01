import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Host keys, the windows of the questions, Review and the renewal of a session. Secrets are in
/// `Unit_App_CredentialPrompts`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PromptCoordinator {
    private let fixture = CoordinatorFixture()
    private let spec = sftp()
    private var coordinator: PromptCoordinator { fixture.coordinator }
    private var queue: PromptQueue { fixture.queue }
    private var states: [ConnectionID: ConnectionState] { fixture.connections.states }

    private func hostKey(_ state: HostKeyState = .unknown, _ fingerprint: String = "SHA256:new") -> HostKeyRequest {
        HostKeyRequest(
            connection: spec.id, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: fingerprint,
            state: state)
    }

    private func confirm(_ request: HostKeyRequest) -> Task<HostKeyDecision, Never> {
        Task.immediate { [coordinator] in await coordinator.confirmHostKey(request) }
    }

    private func answer(_ answer: PromptAnswer, in window: WindowID? = nil) throws {
        queue.answer(try #require(queue.prompt(in: window ?? fixture.window)).id, with: answer)
    }

    /// No window has a prompt.
    private var isQuiet: Bool { queue.openWindows.allSatisfy { queue.prompt(in: $0) == nil } }

    private var connects: Int {
        fixture.engine.requests.count { if case .connect = $0 { true } else { false } }
    }

    // MARK: - Connecting

    @Test("A connect sends the pin and returns with the answer")
    func connect() async throws {
        let pin = Data([1, 2])
        #expect(coordinator.connection(spec.id) == nil)
        let task = Task {
            try await coordinator.connect(spec, isSaved: false, certificatePin: pin, origin: .background)
        }
        let call = try await fixture.engine.next(.connect(spec, certificatePin: pin))
        #expect(states == [spec.id: .connecting] && coordinator.connection(spec.id) == spec)
        fixture.report(spec, .connecting, .connected)
        call.reply(.done)
        try await task.value
        #expect(states == [spec.id: .connected])
    }

    @Test("A connect that fails without a word of the engine does not stay in connecting")
    func connectFails() async throws {
        let task = Task { try await coordinator.connect(spec, isSaved: false, origin: .background) }
        try await fixture.engine.next(.connect(spec, certificatePin: nil)).fail(.connectionLost)
        await #expect(throws: VFSError.connectionLost) { try await task.value }
        #expect(states == [spec.id: .disconnected(.failed(.connectionLost))])
    }

    @Test("What the engine reported about a connect that fails stays")
    func connectFailsAfterReport() async throws {
        let call = try await fixture.connect(spec)
        fixture.report(spec, .disconnected(.failed(.hostKeyRejected)))
        call.fail(.timedOut)
        try await fixture.engine.settle()
        #expect(states == [spec.id: .disconnected(.failed(.hostKeyRejected))])
    }

    // MARK: - Host keys

    private static let replaceable = HostKeyState.changed(
        TrustedHostKey(fingerprint: "SHA256:old", trustedAt: nil, file: "known_hosts", line: 1, isReplaceable: true))
    private static let fixed = HostKeyState.changed(
        TrustedHostKey(fingerprint: "SHA256:old", trustedAt: nil, file: "known_hosts", line: 1, isReplaceable: false))

    @Test("Only a decision that fits the state of the key reaches the engine")
    func decisions() async throws {
        try await fixture.connect(spec)
        let allowed: [(HostKeyState, [HostKeyDecision])] = [
            (.unknown, [.trust, .connectOnce]), (Self.replaceable, [.replace]), (Self.fixed, []),
        ]
        for (state, decisions) in allowed {
            for decision in [HostKeyDecision.trust, .connectOnce, .replace, .cancel] {
                let reply = confirm(hostKey(state))
                #expect(queue.prompt(in: fixture.window)?.content == .request(.hostKey(hostKey(state))))
                try answer(.hostKey(decision))
                #expect(await reply.value == (decisions.contains(decision) ? decision : .cancel))
            }
        }
        let reply = confirm(hostKey())
        try answer(.cancel)
        #expect(await reply.value == .cancel)
    }

    @Test("A connection that the app did not connect gets cancel, and so does every certificate")
    func strangers() async throws {
        #expect(await confirm(hostKey()).value == .cancel)
        try await fixture.connect(spec)
        let certificate = CertificateRequest(
            connection: spec.id, host: "example.org", port: 443, chain: [], problem: .untrustedIssuer)
        #expect(await coordinator.confirmCertificate(certificate) == .cancel)
        fixture.report(spec, .disconnected(.requested))
        #expect(await confirm(hostKey()).value == .cancel)
        #expect(queue.waiting.isEmpty && !coordinator.needsAttention)
    }

    // MARK: - Origins

    @Test("The questions of a connect go to its window until it is connected")
    func foreground() async throws {
        Task { try? await coordinator.connect(spec, isSaved: false, origin: .window(fixture.other)) }
        _ = try await fixture.engine.next(.connect(spec, certificatePin: nil))
        // Other values in a connection that stands: it ends first.
        fixture.report(spec, .disconnected(.requested), .connecting)
        for _ in 1...2 {
            let reply = confirm(hostKey())
            #expect(queue.prompt(in: fixture.window) == nil && !coordinator.needsAttention)
            try answer(.hostKey(.trust), in: fixture.other)
            #expect(await reply.value == .trust)
        }
        fixture.report(spec, .connected)
        let reply = confirm(hostKey())
        #expect(isQuiet && coordinator.needsAttention)
        reply.cancel()
        _ = await reply.value
    }

    @Test("After an idle disconnect every question is a background one, also when the user navigates")
    func afterIdle() async throws {
        try await fixture.connect(spec).reply(.done)
        fixture.report(spec, .connected, .disconnected(.idle), .connecting)
        let reply = fixture.ask(.password, spec)
        try await until { coordinator.needsAttention }
        #expect(isQuiet && coordinator.needsAttention(spec.id) && !coordinator.needsAttention(ConnectionID()))
        reply.cancel()
        #expect(await reply.value == .cancelled)
    }

    @Test("So it is in a reconnection")
    func reconnection() async throws {
        try await fixture.connect(spec).reply(.done)
        fixture.report(spec, .connected, .reconnecting(attempt: 1))
        let reply = confirm(hostKey())
        #expect(isQuiet && coordinator.needsAttention(spec.id))
        reply.cancel()
        _ = await reply.value
    }

    // MARK: - Attention and Review

    @Test("A background question raises no sheet; Review shows it and keeps the later ones in that window")
    func reviewWaiting() async throws {
        try await fixture.connect(spec, origin: .background)
        let first = confirm(hostKey())
        #expect(isQuiet && coordinator.needsAttention && coordinator.needsAttention(spec.id))

        coordinator.review(spec.id, in: fixture.other)
        #expect(queue.prompt(in: fixture.other) != nil && queue.prompt(in: fixture.window) == nil)
        #expect(!coordinator.needsAttention && !coordinator.needsAttention(spec.id))
        coordinator.review(spec.id, in: fixture.other)
        try answer(.hostKey(.trust), in: fixture.other)
        #expect(await first.value == .trust)

        let second = fixture.ask(.password, spec)
        _ = try await fixture.waitForQuestion(in: fixture.other)
        try fixture.type("typed", remember: false, in: fixture.other)
        #expect(await second.value == .secret("typed"))
        #expect(connects == 1)
    }

    @Test("After 2 minutes the attention stays, and Review connects once more, with the questions in that window")
    func reviewAfterLimit() async throws {
        let call = try await fixture.connect(spec, origin: .background)
        let late = confirm(hostKey())
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .seconds(120))
        #expect(await late.value == .cancel)
        #expect(coordinator.needsAttention && queue.waiting.isEmpty)
        fixture.report(spec, .disconnected(.failed(.cancelled)))
        call.fail(.cancelled)
        try await fixture.engine.settle()
        #expect(coordinator.needsAttention(spec.id) && !coordinator.lostQuestion(spec.id))

        coordinator.review(spec.id, in: fixture.window)
        coordinator.review(spec.id, in: fixture.window)
        #expect(!coordinator.needsAttention)
        _ = try await fixture.engine.next(.connect(spec, certificatePin: nil))
        fixture.report(spec, .connecting)
        try await fixture.engine.settle()
        #expect(connects == 2)
        let reply = confirm(hostKey())
        #expect(queue.prompt(in: fixture.window) != nil && !coordinator.needsAttention)
        try answer(.hostKey(.trust))
        #expect(await reply.value == .trust)
    }

    @Test("Review connects with the pin of the last connect, and still remembers a secret")
    func reviewKeepsValues() async throws {
        let pin = Data([1])
        Task { try? await coordinator.connect(spec, isSaved: true, certificatePin: pin, origin: .background) }
        try await fixture.engine.next(.connect(spec, certificatePin: pin)).fail(.timedOut)
        try await fixture.engine.settle()
        coordinator.review(spec.id, in: fixture.window)
        _ = try await fixture.engine.next(.connect(spec, certificatePin: pin))
        fixture.report(spec, .connecting)
        #expect(try await fixture.answer(.password, spec, with: "typed").offersRemember)
    }

    enum Clearing: CaseIterable { case connected, disconnect, connect }

    @Test("What ends the attention after the limit", arguments: Clearing.allCases)
    func attentionEnds(_ clearing: Clearing) async throws {
        try await fixture.connect(spec, origin: .background)
        let late = confirm(hostKey())
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .seconds(120))
        #expect(await late.value == .cancel)
        fixture.report(spec, .disconnected(.failed(.cancelled)), .connecting)
        #expect(coordinator.needsAttention(spec.id), "An attempt in the background does not end it")
        switch clearing {
        case .connected: fixture.report(spec, .connected)
        case .disconnect:
            Task { try? await coordinator.disconnect(spec.id) }
            try await fixture.engine.next(.disconnect(spec.id)).reply(.done)
        case .connect: try await fixture.connect(spec)
        }
        #expect(!coordinator.needsAttention && !coordinator.needsAttention(spec.id))
    }

    @Test("A window that closes turns its question into a background one, and nothing is stored")
    func windowCloses() async throws {
        try await fixture.connect(spec)
        let reply = fixture.ask(.password, spec)
        _ = try await fixture.waitForQuestion()
        queue.windowClosed(fixture.window)
        #expect(isQuiet && coordinator.needsAttention(spec.id))
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .seconds(120))
        #expect(await reply.value == .cancelled)
        #expect(coordinator.needsAttention(spec.id) && fixture.stored.isEmpty)
    }

    // MARK: - Void questions

    @Test("A question that becomes void takes the attention with it, unless another one is left")
    func voidQuestions() async throws {
        try await fixture.connect(spec, origin: .background)
        let (first, second) = (confirm(hostKey()), confirm(hostKey(.unknown, "SHA256:other")))
        first.cancel()
        #expect(await first.value == .cancel)
        #expect(coordinator.needsAttention(spec.id) && !coordinator.lostQuestion(spec.id))
        second.cancel()
        #expect(await second.value == .cancel)
        #expect(!coordinator.needsAttention && coordinator.lostQuestion(spec.id))
        fixture.report(spec, .connecting)
        #expect(!coordinator.lostQuestion(spec.id))
    }

    /// The end of the question and the new state come in either order.
    @Test("The pane can say that a question was lost with its connection", arguments: [true, false])
    func lostQuestion(isStateFirst: Bool) async throws {
        try await fixture.connect(spec)
        let reply = confirm(hostKey())
        #expect(queue.prompt(in: fixture.window) != nil)
        if isStateFirst { fixture.router.receive(.status(.interrupted)) }
        reply.cancel()
        #expect(await reply.value == .cancel)
        if !isStateFirst { fixture.router.receive(.status(.interrupted)) }
        #expect(isQuiet && coordinator.lostQuestion(spec.id) && !coordinator.needsAttention)
        try await fixture.connect(spec)
        #expect(!coordinator.lostQuestion(spec.id))
    }

    @Test("A question that ended because the user disconnected was not lost", arguments: [true, false])
    func disconnectedByUser(isStateFirst: Bool) async throws {
        try await fixture.connect(spec)
        let reply = confirm(hostKey())
        Task { try? await coordinator.disconnect(spec.id) }
        let call = try await fixture.engine.next(.disconnect(spec.id))
        if isStateFirst { fixture.report(spec, .disconnected(.requested)) }
        reply.cancel()
        #expect(await reply.value == .cancel)
        if !isStateFirst { fixture.report(spec, .disconnected(.requested)) }
        call.reply(.done)
        #expect(!coordinator.lostQuestion(spec.id))
    }

    // MARK: - A new session

    private func receive(_ statuses: EngineStatus...) {
        for status in statuses { fixture.router.receive(.status(status)) }
    }

    @Test("A new session with the same engine gets every open connection again, in the background")
    func renewal() async throws {
        let closed = sftp(host: "example.com")
        receive(.starting, JobEngineDouble.running)
        try await fixture.connect(spec).reply(.done)
        fixture.report(spec, .connected)
        try await fixture.connect(closed).reply(.done)
        fixture.report(closed, .connected, .disconnected(.idle))

        receive(.idle, .starting)
        try await fixture.engine.settle()
        #expect(connects == 2)
        receive(JobEngineDouble.running)
        let call = try await fixture.engine.next(.connect(spec, certificatePin: nil))
        try await fixture.engine.settle()
        #expect(connects == 3 && states == [spec.id: .connected, closed.id: .disconnected(.idle)])

        fixture.report(spec, .connecting)
        let reply = confirm(hostKey())
        #expect(isQuiet && coordinator.needsAttention(spec.id))
        reply.cancel()
        _ = await reply.value
        fixture.report(spec, .connected)
        call.reply(.done)
        receive(JobEngineDouble.running)
        try await fixture.engine.settle()
        #expect(connects == 3)
    }

    @Test(
        "An engine that has gone, or runs for the first time, gets nothing",
        arguments: [EngineStatus.interrupted, .stopped])
    func noRenewal(_ status: EngineStatus) async throws {
        try await fixture.connect(spec)
        receive(.starting, JobEngineDouble.running)
        fixture.report(spec, .connected)
        receive(status)
        if status == .stopped { receive(.idle) }
        receive(.starting, JobEngineDouble.running)
        try await fixture.engine.settle()
        #expect(connects == 1 && states == [spec.id: .disconnected(.engineRestarted)])
    }
}
