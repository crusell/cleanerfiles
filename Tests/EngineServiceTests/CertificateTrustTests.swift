import CryptoKit
import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import EngineService

/// The exception table of security.md section 7.2, with an evaluation that the test decides.
@Suite(.tags(.unit, .security), .engineFixture, .timeLimit(.minutes(2)))
struct Unit_Engine_CertificateTrust {
    private static let connection = ConnectionID()

    private let app = AppDouble()
    private let clock = ManualClock()
    private let evaluation = FakeEvaluation()

    // MARK: Helpers

    private func trust(pin: Data? = nil, host: String = TestCertificates.host) -> CertificateTrust {
        CertificateTrust(
            connection: Self.connection, host: host, port: 990, pin: pin, clock: clock,
            evaluate: { [evaluation] in try await evaluation.evaluate($0, host: $1) })
    }

    private func prompts(isReconnection: Bool = false) -> ConnectionPrompts {
        ConnectionPrompts(
            connection: Self.connection, broker: PromptBroker(transport: app), isReconnection: isReconnection
        ) { _ in }
    }

    private var requestCount: Int { app.log.values.count(where: \.isRequest) }

    /// Runs `verify`, checks the question and answers it.
    private func verify(
        _ trust: CertificateTrust, _ leaf: Data, asks problem: CertificateProblem, answer: CertificateDecision,
        host: String = TestCertificates.host, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let prompts = prompts()
        let check = Task { try await trust.verify([leaf], prompts: prompts) }
        let question = await app.nextQuestion()
        #expect(
            question.request
                == .confirmCertificate(
                    CertificateRequest(
                        connection: Self.connection, host: host, port: 990, chain: [FakeEvaluation.summary(leaf)],
                        problem: problem)),
            sourceLocation: sourceLocation)
        try app.answer(question.id, answer)
        try await check.value
    }

    private func expectRefusal(
        sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
    ) async {
        let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) { try await body() }
        guard case .certificateRejected(let reason) = error else {
            Issue.record("Not certificateRejected: \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
        #expect(!reason.contains(TestCertificates.host), sourceLocation: sourceLocation)
    }

    /// The event goes through a queue.
    private func waitForStaleEvents(_ count: Int) async throws {
        try await waitUntil { [app] in app.staleEvents.count >= count }
        #expect(app.staleEvents == Array(repeating: Self.connection, count: count))
    }

    // MARK: The exception table

    @Test(arguments: [
        (CertificateFailure.untrustedIssuer, CertificateProblem.untrustedIssuer),
        (.hostNameMismatch, .hostNameMismatch), (.notValidNow, .notValidNow),
    ])
    func aFailureWithAnException(failure: CertificateFailure, problem: CertificateProblem) async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = [failure]
        let trust = trust()
        await expectRefusal { try await verify(trust, leaf, asks: problem, answer: .cancel) }
        #expect(throws: VFSError.self) { try trust.verifyDataConnection([leaf]) }
        try await verify(trust, leaf, asks: problem, answer: .accept)
        #expect(requestCount == 2)
    }

    @Test(arguments: [
        ([CertificateFailure.notValidNow, .untrustedIssuer, .hostNameMismatch], CertificateProblem.untrustedIssuer),
        ([.notValidNow, .hostNameMismatch], .hostNameMismatch),
    ])
    func theFirstOfSeveralIsNamed(failures: [CertificateFailure], problem: CertificateProblem) async throws {
        evaluation.result = Set(failures)
        try await verify(trust(), TestCertificates.made().selfSigned, asks: problem, answer: .accept)
    }

    /// `other` stands for the row "Protocol below TLS 1.2, or handshake failure". Such a handshake never gets here: the
    /// suites Unit_FTP_TLSMinimum and Unit_FTP_CertificateCheck cover it.
    @Test(arguments: [[CertificateFailure.revoked], [.untrustedIssuer, .revoked], [.other], [.notValidNow, .other]])
    func aFailureWithoutException(failures: [CertificateFailure]) async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = Set(failures)
        for pin in [nil, FakeEvaluation.hash(leaf)] {
            await expectRefusal { try await trust(pin: pin).verify([leaf], prompts: prompts()) }
        }
        // Nor does it help that the user accepted the leaf before.
        let trust = trust()
        evaluation.result = [.untrustedIssuer]
        try await verify(trust, leaf, asks: .untrustedIssuer, answer: .accept)
        evaluation.result = Set(failures)
        await expectRefusal { try await trust.verify([leaf], prompts: prompts()) }
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
        #expect(requestCount == 1)
    }

    @Test(arguments: ["s3.eu-north-1.amazonaws.com", "Bucket.S3.AmazonAWS.com", "s3.amazonaws.com."])
    func anAmazonEndpoint(host: String) async throws {
        let leaf = try await TestCertificates.made().selfSigned
        for failure in [CertificateFailure.untrustedIssuer, .hostNameMismatch, .notValidNow] {
            evaluation.result = [failure]
            for pin in [nil, FakeEvaluation.hash(leaf)] {
                await expectRefusal { try await trust(pin: pin, host: host).verify([leaf], prompts: prompts()) }
            }
        }
        #expect(requestCount == 0)
        evaluation.result = []
        try await trust(host: host).verify([leaf], prompts: prompts())
    }

    @Test(arguments: ["amazonaws.com.example.org", "notamazonaws.com"])
    func aHostThatOnlyLooksLikeAmazon(host: String) async throws {
        evaluation.result = [.untrustedIssuer]
        try await verify(
            trust(host: host), TestCertificates.made().selfSigned, asks: .untrustedIssuer, answer: .accept, host: host)
    }

    @Test(arguments: [[], [Data()], [Data("no certificate".utf8)]])
    func noCertificate(chain: [Data]) async {
        let trust = trust()
        await expectRefusal { try await trust.verify(chain, prompts: prompts()) }
        await expectRefusal { try trust.verifyDataConnection(chain) }
        #expect(evaluation.count == 0)
    }

    // MARK: The pin

    @Test func aMatchingPinConnectsWithoutAQuestion() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        for failure in [CertificateFailure.untrustedIssuer, .hostNameMismatch, .notValidNow] {
            evaluation.result = [failure]
            try await trust(pin: FakeEvaluation.hash(leaf)).verify([leaf], prompts: prompts())
        }
        #expect(app.log.values.isEmpty)
    }

    @Test func anotherPinAsksAboutTheChange() async throws {
        let made = try await TestCertificates.made()
        evaluation.result = [.untrustedIssuer]
        let trust = trust(pin: FakeEvaluation.hash(made.otherSelfSigned))
        await expectRefusal { try await verify(trust, made.selfSigned, asks: .pinChanged, answer: .cancel) }
        // A refusal changes nothing.
        try await trust.verify([made.otherSelfSigned], prompts: prompts())
        #expect(requestCount == 1)
    }

    @Test func theAcceptedLeafReplacesThePin() async throws {
        let made = try await TestCertificates.made()
        evaluation.result = [.untrustedIssuer]
        let trust = trust(pin: FakeEvaluation.hash(made.otherSelfSigned))
        try await verify(trust, made.selfSigned, asks: .pinChanged, answer: .accept)
        try await trust.verify([made.selfSigned], prompts: prompts())
        #expect(requestCount == 1)
        // The old one is now the one that differs.
        await expectRefusal { try await verify(trust, made.otherSelfSigned, asks: .pinChanged, answer: .cancel) }
        // Nor is there a pin left that could be stale.
        evaluation.result = []
        try await trust.verify([made.selfSigned], prompts: prompts())
        try await verifyNoStaleEvent()
    }

    @Test func anAcceptedLeafReplacesTheOneBefore() async throws {
        let made = try await TestCertificates.made()
        evaluation.result = [.untrustedIssuer]
        let trust = trust()
        try await verify(trust, made.selfSigned, asks: .untrustedIssuer, answer: .accept)
        try await verify(trust, made.otherSelfSigned, asks: .pinChanged, answer: .accept)
        try await trust.verify([made.otherSelfSigned], prompts: prompts())
        #expect(requestCount == 2)
        // The first one is excused no more.
        await expectRefusal { try await verify(trust, made.selfSigned, asks: .pinChanged, answer: .cancel) }
    }

    /// The whole 32 bytes count.
    @Test func aPinOfAnotherLengthMatchesNothing() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let hash = FakeEvaluation.hash(leaf)
        evaluation.result = [.untrustedIssuer]
        for pin in [Data(), hash.prefix(31), hash + [0], leaf] {
            await expectRefusal { try await verify(trust(pin: pin), leaf, asks: .pinChanged, answer: .cancel) }
        }
    }

    @Test func aPinThatIsNotNeededIsReportedOnce() async throws {
        let made = try await TestCertificates.made()
        let trust = trust(pin: FakeEvaluation.hash(made.selfSigned))
        // Nobody is there to hear it.
        try await trust.verify([made.selfSigned], prompts: nil)
        #expect(app.log.values.isEmpty)
        for _ in 0..<2 { try await trust.verify([made.selfSigned], prompts: prompts()) }
        try await waitForStaleEvents(1)
        // It is forgotten here too.
        evaluation.result = [.untrustedIssuer]
        try await verify(trust, made.selfSigned, asks: .untrustedIssuer, answer: .accept)
        #expect(app.staleEvents.count == 1)
    }

    @Test func withoutAPinNothingIsReported() async throws {
        try await trust().verify([TestCertificates.made().selfSigned], prompts: prompts())
        try await verifyNoStaleEvent()
    }

    /// A question comes after every event in the queue.
    private func verifyNoStaleEvent() async throws {
        let broker = prompts()
        let question = Task { _ = try await broker.needCredential(.password, prompt: "Password:") }
        _ = await app.nextQuestion()
        question.cancel()
        #expect(app.staleEvents.isEmpty)
    }

    // MARK: Without questions

    @Test func withoutPromptsANewLeafIsRefused() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = [.untrustedIssuer]
        await expectRefusal { try await trust().verify([leaf], prompts: nil) }
        #expect(app.log.values.isEmpty)
    }

    @Test func withoutPromptsWhatIsKnownIsAccepted() async throws {
        let made = try await TestCertificates.made()
        try await trust().verify([made.selfSigned], prompts: nil)
        evaluation.result = [.untrustedIssuer]
        try await trust(pin: FakeEvaluation.hash(made.selfSigned)).verify([made.selfSigned], prompts: nil)
        #expect(app.log.values.isEmpty)

        let trust = trust()
        try await verify(trust, made.selfSigned, asks: .untrustedIssuer, answer: .accept)
        try await trust.verify([made.selfSigned], prompts: nil)
        #expect(requestCount == 1)
    }

    @Test func aReconnectionAsksNothing() async throws {
        let made = try await TestCertificates.made()
        evaluation.result = [.untrustedIssuer]
        let trust = trust()
        try await verify(trust, made.selfSigned, asks: .untrustedIssuer, answer: .accept)
        let reconnection = prompts(isReconnection: true)
        try await trust.verify([made.selfSigned], prompts: reconnection)
        #expect(reconnection.trustRefusal == nil)
        await expectRefusal { try await trust.verify([made.otherSelfSigned], prompts: reconnection) }
        #expect(
            reconnection.trustRefusal
                == .certificateRejected(reason: "A reconnection does not ask about a certificate."))
        #expect(requestCount == 1)
    }

    /// For example because it has expired since.
    @Test func aLeafThatWasOnlyTrustedByTheSystemIsNotExcused() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let trust = trust()
        try await trust.verify([leaf], prompts: prompts())
        try trust.verifyDataConnection([leaf])
        evaluation.result = [.notValidNow]
        await expectRefusal { try await trust.verify([leaf], prompts: nil) }
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
        await expectRefusal { try await verify(trust, leaf, asks: .notValidNow, answer: .cancel) }
    }

    // MARK: No result

    /// Nothing is accepted, but the connection can be tried again.
    @Test func anEvaluationThatTakesTooLongTimesOut() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let gate = Gate()
        evaluation.gate = gate
        let trust = trust(pin: FakeEvaluation.hash(leaf))
        let check = Task { try await trust.verify([leaf], prompts: prompts()) }
        await clock.waitForSleeper()
        #expect(clock.sleeps == [.seconds(15)])
        clock.advance(by: .seconds(15))
        await #expect(throws: VFSError.timedOut) { try await check.value }
        // The late result is good, and changes nothing.
        gate.open()
        try await waitUntil { [evaluation] in evaluation.finished == 1 }
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
        #expect(app.log.values.isEmpty)
    }

    @Test func anEvaluationThatTakesTooLongTakesNothingFromOtherSessions() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let trust = trust()
        try await trust.verify([leaf], prompts: prompts())
        let gate = Gate()
        defer { gate.open() }
        evaluation.gate = gate
        let check = Task { try await trust.verify([leaf], prompts: nil) }
        await clock.waitForSleeper()
        clock.advance(by: .seconds(15))
        await #expect(throws: VFSError.timedOut) { try await check.value }
        try trust.verifyDataConnection([leaf])
    }

    @Test(arguments: [VFSError.connectionLost, .cancelled])
    func anEvaluationThatFailsRefuses(error: VFSError) async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.error = error
        let trust = trust(pin: FakeEvaluation.hash(leaf))
        await expectRefusal { try await trust.verify([leaf], prompts: prompts()) }
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
        #expect(app.log.values.isEmpty)
    }

    @Test func aCancellationRefuses() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let gate = Gate()
        evaluation.gate = gate
        let trust = trust()
        let check = Task { try await trust.verify([leaf], prompts: prompts()) }
        try await waitUntil { gate.waiterCount == 1 }
        check.cancel()
        await #expect(throws: VFSError.cancelled) { try await check.value }
        gate.open()
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
    }

    @Test func aCancelledQuestionRefuses() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = [.untrustedIssuer]
        let trust = trust()
        let check = Task { try await trust.verify([leaf], prompts: prompts()) }
        let question = await app.nextQuestion()
        check.cancel()
        await #expect(throws: VFSError.cancelled) { try await check.value }
        #expect(await app.nextCancelled() == question.id)
        await expectRefusal { try await trust.verify([leaf], prompts: nil) }
    }

    /// Another session of the link can be using the leaf.
    @Test func aCancellationTakesNoLeafAway() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let trust = trust()
        try await trust.verify([leaf], prompts: nil)
        let gate = Gate()
        evaluation.gate = gate
        let check = Task { try await trust.verify([leaf], prompts: nil) }
        try await waitUntil { gate.waiterCount == 1 }
        check.cancel()
        await #expect(throws: VFSError.cancelled) { try await check.value }
        gate.open()
        try trust.verifyDataConnection([leaf])
    }

    // MARK: Data connections

    @Test func aDataConnectionWithALeafThatTheSystemTrusts() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let trust = trust()
        try await trust.verify([leaf], prompts: prompts())
        try trust.verifyDataConnection([leaf])
        #expect(evaluation.count == 1)
    }

    @Test func aDataConnectionWithALeafThatMatchedThePin() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = [.untrustedIssuer]
        let trust = trust(pin: FakeEvaluation.hash(leaf))
        // The pin alone is not enough: the control connection comes first.
        await expectRefusal { try trust.verifyDataConnection([leaf]) }
        try await trust.verify([leaf], prompts: prompts())
        try trust.verifyDataConnection([leaf])
        #expect(evaluation.count == 1)
        #expect(requestCount == 0)
    }

    @Test func aDataConnectionWithALeafThatTheUserAccepted() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        evaluation.result = [.untrustedIssuer]
        let trust = trust()
        try await verify(trust, leaf, asks: .untrustedIssuer, answer: .accept)
        try trust.verifyDataConnection([leaf])
        #expect(evaluation.count == 1)
        #expect(requestCount == 1)
    }

    @Test func aDataConnectionWithAnotherLeaf() async throws {
        let made = try await TestCertificates.made()
        let trust = trust()
        try await trust.verify([made.selfSigned], prompts: prompts())
        await expectRefusal { try trust.verifyDataConnection([made.otherSelfSigned, made.selfSigned]) }
        #expect(evaluation.count == 1)
        #expect(app.log.values.isEmpty)
    }

    // MARK: Through the engine

    @Test func thePinComesWithConnectAndTheEventReachesTheApp() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let engine = EngineFixture.current!.makeEngine()
        engine.backends.register(.ftpsExplicit) { [evaluation] spec, context in
            CertificateLink(
                leaf: leaf,
                trust: CertificateTrust(
                    connection: spec.id, host: spec.host, port: 21, pin: context.certificatePin,
                    evaluate: { try await evaluation.evaluate($0, host: $1) }))
        }
        let client = Client(engine)
        client.post(.hello(EngineFixture.current!.hello()))
        let pin = FakeEvaluation.hash(leaf)

        evaluation.result = [.untrustedIssuer]
        let pinned = ConnectionSpec(protocol: .ftpsExplicit, host: TestCertificates.host)
        #expect(await client.ask(.connect(pinned, certificatePin: pin)) == .done)
        #expect(client.app.staleEvents.isEmpty)

        evaluation.result = []
        let trusted = ConnectionSpec(protocol: .ftpsExplicit, host: TestCertificates.host)
        #expect(await client.ask(.connect(trusted, certificatePin: pin)) == .done)
        try await waitUntil { client.app.staleEvents == [trusted.id] }
        #expect(client.app.log.values.filter(\.isRequest).isEmpty)
    }
}

extension AppDouble {
    fileprivate var staleEvents: [ConnectionID] {
        log.values.compactMap { if case .event(.certificatePinIsStale(let id)) = $0 { id } else { nil } }
    }
}

/// Says what the test wants, at first that the system trusts everything.
final class FakeEvaluation: Sendable {
    private struct State {
        var result: Set<CertificateFailure> = []
        var error: VFSError?
        var gate: Gate?
        var chains: [[Data]] = []
        var finished = 0
    }

    private let state = Mutex(State())

    var result: Set<CertificateFailure> {
        get { state.withLock { $0.result } }
        set { state.withLock { $0.result = newValue } }
    }
    var error: VFSError? {
        get { state.withLock { $0.error } }
        set { state.withLock { $0.error = newValue } }
    }
    /// The evaluation waits for it, and hears no cancellation, like that of the system.
    var gate: Gate? {
        get { state.withLock { $0.gate } }
        set { state.withLock { $0.gate = newValue } }
    }
    /// Every chain that was to be evaluated.
    var chains: [[Data]] { state.withLock { $0.chains } }
    var count: Int { chains.count }
    var finished: Int { state.withLock { $0.finished } }

    func evaluate(_ chain: [Data], host: String) async throws -> CertificateEvaluation {
        state.withLock { $0.chains.append(chain) }
        await gate?.waitDeaf()
        defer { state.withLock { $0.finished += 1 } }
        if let error { throw error }
        return CertificateEvaluation(failures: result, chain: chain.map(Self.summary))
    }

    static func hash(_ certificate: Data) -> Data { Data(SHA256.hash(data: certificate)) }

    static func summary(_ certificate: Data) -> CertificateSummary {
        CertificateSummary(
            subject: "subject", issuer: "issuer", notBefore: Date(timeIntervalSince1970: 0),
            notAfter: Date(timeIntervalSince1970: 1), sha256: hash(certificate))
    }
}

/// A server that shows one certificate.
private struct CertificateLink: BackendLink {
    let leaf: Data
    let trust: CertificateTrust

    func connect(prompts: ConnectionPrompts) async throws { try await trust.verify([leaf], prompts: prompts) }
    func openSession() async throws -> BackendSession {
        let server = FakeServer()
        server.set { $0.open = [1] }
        return BackendSession(fileSystem: FakeFileSystem(server: server, session: 1)) {}
    }
    func close() async {}
}
