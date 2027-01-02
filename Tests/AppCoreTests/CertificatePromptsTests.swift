import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The stored pins, in memory.
@MainActor
private final class FakePins: CertificatePinStore {
    struct Stored: Equatable {
        let sha256: Data
        let spec: ConnectionSpec
    }

    var pins: [ConnectionID: Data] = [:]
    private(set) var stored: [Stored] = []
    private(set) var deleted: [Data] = []
    private(set) var reads = 0
    var fails = false
    /// A reader waits for as long as this is true.
    var isSlow = false

    func storeCertificatePin(_ sha256: Data, acceptedFor spec: ConnectionSpec) async throws {
        stored.append(Stored(sha256: sha256, spec: spec))
        if fails { throw CocoaError(.fileWriteNoPermission) }
        pins[spec.id] = sha256
    }

    func deleteCertificatePin(_ sha256: Data, for id: ConnectionID) async throws {
        deleted.append(sha256)
        if fails { throw CocoaError(.fileWriteNoPermission) }
        if pins[id] == sha256 { pins[id] = nil }
    }

    func certificatePin(for id: ConnectionID) async -> Data? {
        reads += 1
        while isSlow, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        return pins[id]
    }
}

/// What the coordinator does with a question about a certificate, and which pin it sends. The decision itself is in
/// `Unit_Engine_CertificateTrust`, the sheet in `Unit_App_TrustPrompts`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_CertificatePrompts {
    private let fixture = CoordinatorFixture()
    private let pins = FakePins()
    private let spec = ConnectionSpec(name: "Example", protocol: .ftp, host: "example.org")
    private let leaf = Data(repeating: 1, count: 32)
    private let otherLeaf = Data(repeating: 2, count: 32)
    private let oldPin = Data(repeating: 3, count: 32)
    private var coordinator: PromptCoordinator { fixture.coordinator }
    private var queue: PromptQueue { fixture.queue }

    init() { fixture.coordinator.certificatePins = pins }

    // MARK: The engine and the user

    private func request(
        _ leaf: Data?, host: String = "example.org", port: UInt16 = 21, problem: CertificateProblem = .untrustedIssuer
    ) -> CertificateRequest {
        let chain = leaf.map {
            [
                CertificateSummary(
                    subject: "s", issuer: "i", notBefore: .distantPast, notAfter: .distantFuture, sha256: $0)
            ]
        }
        return CertificateRequest(
            connection: spec.id, host: host, port: port, chain: chain ?? [], problem: problem)
    }

    private func confirm(_ request: CertificateRequest) -> Task<CertificateDecision, Never> {
        Task.immediate { [coordinator] in await coordinator.confirmCertificate(request) }
    }

    private var isAsked: Bool { queue.prompt(in: fixture.window) != nil }

    /// nil, and a failure, if the user is asked after all: the answer would never come.
    private func withoutSheet(_ request: CertificateRequest) async -> CertificateDecision? {
        let reply = confirm(request)
        guard queue.waiting.isEmpty else {
            Issue.record("The user is asked")
            reply.cancel()
            _ = await reply.value
            return nil
        }
        return await reply.value
    }

    /// The sheet shows, and the user answers.
    private func answer(_ leaf: Data, _ answer: PromptAnswer = .certificate(.accept)) async throws
        -> CertificateDecision
    {
        let reply = confirm(request(leaf))
        let prompt = try #require(queue.prompt(in: fixture.window))
        #expect(prompt.content == .request(.certificate(request(leaf))))
        queue.answer(prompt.id, with: answer)
        return await reply.value
    }

    /// The engine gets a `connect` with the pin `sent`.
    @discardableResult
    private func connect(
        _ spec: ConnectionSpec? = nil, isSaved: Bool = true, pin: Data? = nil, sent: Data?
    ) async throws -> JobEngineDouble.Call {
        let spec = spec ?? self.spec
        Task {
            try? await coordinator.connect(
                spec, isSaved: isSaved, certificatePin: pin, origin: .window(fixture.window))
        }
        return try await fixture.engine.next(.connect(spec, certificatePin: sent))
    }

    /// Connected, after the user has accepted `leaf`.
    private func connectAndAccept(isSaved: Bool = true, pin: Data? = nil) async throws {
        let call = try await connect(isSaved: isSaved, pin: pin, sent: pin)
        fixture.report(spec, .connecting)
        #expect(try await answer(leaf) == .accept)
        fixture.report(spec, .connected)
        call.reply(.done)
    }

    private func reportStalePin() {
        fixture.router.certificatePins = coordinator
        fixture.router.receive(.event(.certificatePinIsStale(spec.id)))
    }

    // MARK: - The answer

    @Test("Continue stores the leaf with the spec, but only for a saved connection", arguments: [true, false])
    func accept(isSaved: Bool) async throws {
        try await connectAndAccept(isSaved: isSaved)
        #expect(pins.stored == (isSaved ? [FakePins.Stored(sha256: leaf, spec: spec)] : []))
    }

    @Test("A store that fails does not change the answer")
    func storeFails() async throws {
        pins.fails = true
        try await connectAndAccept()
        #expect(pins.stored.count == 1)
    }

    @Test("Any other answer is cancel and stores nothing")
    func otherAnswers() async throws {
        try await connect(sent: nil)
        fixture.report(spec, .connecting)
        for other in [PromptAnswer.cancel, .certificate(.cancel), .hostKey(.trust), .timedOut] {
            #expect(try await answer(leaf, other) == .cancel)
        }
        #expect(pins.stored.isEmpty)
    }

    @Test("A question that becomes void is cancelled and stores nothing, also when it was just accepted")
    func void() async throws {
        try await connect(sent: nil)
        fixture.report(spec, .connecting)
        let first = confirm(request(leaf))
        #expect(isAsked)
        first.cancel()
        #expect(await first.value == .cancel)

        let second = confirm(request(leaf))
        let prompt = try #require(queue.prompt(in: fixture.window))
        second.cancel()
        queue.answer(prompt.id, with: .certificate(.accept))
        #expect(await second.value == .cancel)
        #expect(pins.stored.isEmpty && !isAsked)
    }

    @Test("A window that closes leaves a background question, which ends in cancel")
    func windowCloses() async throws {
        try await connect(sent: nil)
        fixture.report(spec, .connecting)
        let reply = confirm(request(leaf))
        queue.windowClosed(fixture.window)
        #expect(coordinator.needsAttention(spec.id))
        await fixture.clock.waitForSleeper()
        fixture.clock.advance(by: .seconds(120))
        #expect(await reply.value == .cancel)
        #expect(pins.stored.isEmpty)
    }

    /// S3 with virtual-hosted addressing sends requests to `<bucket>.<host>` (security.md section 7.2).
    @Test("For a URL, a host below the endpoint's is asked about, accepted for itself only, and gets no pin")
    func hostBelowTheEndpoint() async throws {
        var dav = ConnectionSpec(name: "DAV", protocol: .webdav, host: "example.org")
        var options = WebDAVOptions()
        options.url = "https://example.org/dav"
        dav.options = .webdav(options)
        func question(_ host: String, port: UInt16 = 443) -> CertificateRequest {
            CertificateRequest(
                connection: dav.id, host: host, port: port,
                chain: [
                    CertificateSummary(
                        subject: "s", issuer: "i", notBefore: .distantPast, notAfter: .distantFuture, sha256: leaf)
                ], problem: .untrustedIssuer)
        }
        func accept(_ request: CertificateRequest) async throws -> CertificateDecision {
            let reply = confirm(request)
            let prompt = try #require(queue.prompt(in: fixture.window))
            #expect(prompt.content == .request(.certificate(request)))
            queue.answer(prompt.id, with: .certificate(.accept))
            return await reply.value
        }
        try await connect(dav, sent: nil)
        fixture.report(dav, .connecting)

        #expect(try await accept(question("bucket.example.org")) == .accept)
        #expect(pins.stored.isEmpty, "A pin holds for the endpoint's own host only")
        #expect(await withoutSheet(question("bucket.example.org")) == .accept, "Accepted for this host")
        #expect(try await accept(question("example.org")) == .accept, "Not for another")
        #expect(pins.stored == [FakePins.Stored(sha256: leaf, spec: dav)])
        for refused in [question("example.net"), question("bucket.example.org", port: 8443), question("org")] {
            #expect(await withoutSheet(refused) == .cancel)
        }
        fixture.report(dav, .disconnected(.requested))
    }

    @Test("A question for another server, or without a leaf, is refused without a sheet")
    func refused() async throws {
        #expect(await withoutSheet(request(leaf)) == .cancel, "The app has not connected it")
        var spec = self.spec
        spec.port = 2121
        try await connect(spec, sent: nil)
        fixture.report(spec, .connecting)
        for refused in [
            request(leaf, host: "example.net", port: 2121), request(leaf, port: 21), request(nil, port: 2121),
            request(Data(repeating: 1, count: 31), port: 2121), request(Data(), port: 2121),
        ] {
            #expect(await withoutSheet(refused) == .cancel)
        }
        fixture.report(spec, .disconnected(.requested))
        #expect(await withoutSheet(request(leaf, port: 2121)) == .cancel)
        #expect(pins.stored.isEmpty)
    }

    // MARK: - Other values

    @Test("A question of the old login after a connect with other values is refused without a sheet")
    func otherValues() async throws {
        try await connect(sent: nil)
        fixture.report(spec, .connecting)
        var new = spec
        new.user = "other"
        try await connect(new, sent: nil)
        #expect(await withoutSheet(request(leaf)) == .cancel)
        fixture.report(new, .disconnected(.requested), .connecting)
        #expect(try await answer(leaf) == .accept)
        #expect(pins.stored == [FakePins.Stored(sha256: leaf, spec: new)])
    }

    /// The engine takes the sheet away only later.
    @Test("Continue for an address that the app has left stores nothing", arguments: [true, false])
    func lateAnswer(newLoginHasBegun: Bool) async throws {
        try await connect(sent: nil)
        fixture.report(spec, .connecting)
        let reply = confirm(request(leaf))
        let prompt = try #require(queue.prompt(in: fixture.window))
        var new = spec
        new.host = "example.net"
        try await connect(new, sent: nil)
        if newLoginHasBegun { fixture.report(new, .disconnected(.requested), .connecting) }
        queue.answer(prompt.id, with: .certificate(.accept))
        #expect(await reply.value == .cancel)
        #expect(pins.stored.isEmpty)
        if !newLoginHasBegun { fixture.report(new, .disconnected(.requested), .connecting) }
        let next = confirm(request(leaf, host: "example.net"))
        #expect(isAsked)
        next.cancel()
        _ = await next.value
    }

    // MARK: - The memory

    @Test("After an idle disconnect the same leaf needs no sheet, and another one asks", arguments: [true, false])
    func afterIdle(isSaved: Bool) async throws {
        try await connectAndAccept(isSaved: isSaved, pin: oldPin)
        fixture.report(spec, .disconnected(.idle), .connecting)
        // The engine compares with the pin that it got first.
        #expect(await withoutSheet(request(leaf, problem: .pinChanged)) == .accept)
        #expect(pins.stored.count == (isSaved ? 1 : 0))

        let other = confirm(request(otherLeaf))
        #expect(coordinator.needsAttention(spec.id))
        other.cancel()
        #expect(await other.value == .cancel)
    }

    @Test("A cancelled task gets cancel, also for a leaf that is known")
    func cancelledTask() async throws {
        try await connectAndAccept()
        let reply = Task { await coordinator.confirmCertificate(request(leaf)) }
        reply.cancel()
        #expect(await reply.value == .cancel)
    }

    enum End: CaseIterable { case disconnect, otherAddress, failed, requested, engineGone }

    @Test("What ends the memory", arguments: End.allCases)
    func memoryEnds(_ end: End) async throws {
        try await connectAndAccept(isSaved: false)
        switch end {
        case .disconnect:
            fixture.report(spec, .disconnected(.idle))
            Task { try? await coordinator.disconnect(spec.id) }
            try await fixture.engine.next(.disconnect(spec.id)).reply(.done)
        case .otherAddress:
            fixture.report(spec, .disconnected(.idle))
            var new = spec
            new.port = 2121
            try await connect(new, isSaved: false, sent: nil)
        case .failed: fixture.report(spec, .disconnected(.failed(.connectionLost)))
        case .requested: fixture.report(spec, .disconnected(.requested))
        case .engineGone: fixture.router.receive(.status(.interrupted))
        }
        try await connect(isSaved: false, sent: nil)
        fixture.report(spec, .disconnected(.idle), .connecting)
        let reply = confirm(request(leaf))
        #expect(isAsked || coordinator.needsAttention(spec.id))
        reply.cancel()
        _ = await reply.value
    }

    // MARK: - Which pin is sent

    @Test("A connect with the newly stored pin sends the one that the engine has, and ends nothing")
    func newPinWhileConnected() async throws {
        try await connectAndAccept(pin: oldPin)
        #expect(pins.pins[spec.id] == leaf)
        try await connect(pin: leaf, sent: oldPin)
        // The login goes on, so its questions count.
        #expect(try await answer(otherLeaf) == .accept)
        try await connect(pin: otherLeaf, sent: oldPin)
    }

    @Test("So does a connect without a pin after a stale one")
    func noPinAfterStale() async throws {
        try await connect(pin: oldPin, sent: oldPin).reply(.done)
        fixture.report(spec, .connecting)
        reportStalePin()
        fixture.report(spec, .connected)
        try await connect(sent: oldPin).reply(.done)
        // Still known after that one.
        try await connect(sent: oldPin)
        #expect(try await answer(leaf) == .accept)
    }

    @Test("Any other pin is another value", arguments: [true, false])
    func otherPin(isNil: Bool) async throws {
        try await connectAndAccept(pin: oldPin)
        let pin = isNil ? nil : otherLeaf
        try await connect(pin: pin, sent: pin)
        #expect(await withoutSheet(request(leaf)) == .cancel)
        #expect(!isAsked)
        // The pin of the other login was sent last, so the accepted one is a change again.
        try await connect(pin: leaf, sent: leaf)
    }

    @Test("Another user gets the pin that was passed")
    func otherUser() async throws {
        try await connectAndAccept()
        var new = spec
        new.user = "other"
        try await connect(new, pin: leaf, sent: leaf)
        #expect(await withoutSheet(request(leaf)) == .cancel)
    }

    @Test(
        "After the end of the connection exactly the passed pin is sent",
        arguments: [DisconnectReason.idle, .requested])
    func closed(_ reason: DisconnectReason) async throws {
        try await connectAndAccept(pin: oldPin)
        reportStalePin()
        fixture.report(spec, .disconnected(reason))
        try await connect(pin: leaf, sent: leaf)
        fixture.report(spec, .connecting, .disconnected(reason))
        try await connect(sent: nil)
    }

    @Test("A new session of the engine gets the pin that the engine has")
    func renewal() async throws {
        try await connectAndAccept(pin: oldPin)
        for status in [EngineStatus.idle, .starting, JobEngineDouble.running] {
            fixture.router.receive(.status(status))
        }
        _ = try await fixture.engine.next(.connect(spec, certificatePin: oldPin))
    }

    // MARK: - Review

    /// A question in the background got no answer, and the connection ended.
    private func leaveUnanswered(isSaved: Bool) async throws {
        try await connect(isSaved: isSaved, pin: oldPin, sent: oldPin).fail(.cancelled)
        fixture.report(spec, .connecting, .connected, .disconnected(.idle))
        try await fixture.engine.settle()
    }

    @Test("Review of a closed connection sends the stored pin; an ad-hoc one has none", arguments: [true, false])
    func review(isSaved: Bool) async throws {
        try await leaveUnanswered(isSaved: isSaved)
        pins.pins[spec.id] = leaf
        coordinator.review(spec.id, in: fixture.window)
        coordinator.review(spec.id, in: fixture.window)
        _ = try await fixture.engine.next(.connect(spec, certificatePin: isSaved ? leaf : oldPin))
        try await fixture.engine.settle()
        #expect(fixture.engine.requests.count == 2)
        #expect(isSaved || pins.reads == 0)
    }

    @Test("Review of an open connection sends the same again")
    func reviewOpen() async throws {
        try await connectAndAccept(pin: oldPin)
        coordinator.review(spec.id, in: fixture.window)
        _ = try await fixture.engine.next(.connect(spec, certificatePin: oldPin))
        #expect(pins.reads == 0)
    }

    @Test("Review sends nothing when the user has gone on before the pin was read")
    func reviewOvertaken() async throws {
        try await leaveUnanswered(isSaved: true)
        pins.isSlow = true
        coordinator.review(spec.id, in: fixture.window)
        try await until { pins.reads == 1 }
        try await connect(pin: otherLeaf, sent: otherLeaf)
        pins.isSlow = false
        try await fixture.engine.settle()
        #expect(fixture.engine.requests.count == 2)
    }

    // MARK: - Stale pins

    @Test("The app deletes the pin that was sent, and a newer one stays", arguments: [false, true])
    func stale(hasNewer: Bool) async throws {
        try await connect(pin: oldPin, sent: oldPin)
        fixture.report(spec, .connecting)
        pins.pins[spec.id] = hasNewer ? leaf : oldPin
        reportStalePin()
        try await until { !pins.deleted.isEmpty }
        #expect(pins.deleted == [oldPin] && pins.pins[spec.id] == (hasNewer ? leaf : nil))
    }

    @Test("A report of the old login does not delete the pin of the new one")
    func staleOfOldLogin() async throws {
        try await connect(pin: oldPin, sent: oldPin)
        fixture.report(spec, .connecting, .connected)
        pins.pins[spec.id] = leaf
        try await connect(pin: leaf, sent: leaf)
        reportStalePin()
        try await fixture.engine.settle()
        #expect(pins.deleted.isEmpty && pins.pins[spec.id] == leaf)
    }

    @Test("Events that the coordinator does not know are dropped")
    func unknown() async throws {
        #expect(!coordinator.receive(.certificatePinIsStale(ConnectionID())))
        try await connect(sent: nil)
        #expect(coordinator.receive(.certificatePinIsStale(spec.id)))
        #expect(!coordinator.receive(.unknown(name: "other")))
        try await fixture.engine.settle()
        #expect(pins.deleted.isEmpty)
    }
}
