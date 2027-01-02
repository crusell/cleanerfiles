import Diagnostics
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// The verifier on the control connection (security.md sections 7.1 and 7.2). No root is trusted here, so that only the
/// verifier can accept a certificate.
@Suite(.tags(.ftp), .timeLimit(.minutes(2)))
struct Unit_FTP_CertificateCheck {
    private static let refusal = VFSError.other(domain: "test", code: 1, message: "refused")
    private static let unverified = VFSError.certificateRejected(reason: "the certificate could not be verified")
    private struct Another: Error {}

    // MARK: - The decision

    @Test(arguments: LoginWay.all)
    func anAcceptedCertificateConnects(way: LoginWay) async throws {
        let server = FTPSServer()
        let asked = Recorder<(chain: [[UInt8]], use: CertificateUse)>()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let session = try await way.connect(to: tls) { asked.append(($0, $1)) }
            await session.disconnect()
            #expect(asked.values.map(\.use) == [.control])
            let leaf = try tls.certificate.toDERBytes()
            #expect(asked.values.first?.chain == [leaf])
        }
        #expect(server.lines.contains(.init(text: "USER demo", isEncrypted: true)))
    }

    @Test(arguments: LoginWay.all)
    func aRefusalIsTheErrorOfTheAttempt(way: LoginWay) async throws {
        for (thrown, expected) in [
            (Self.refusal as any Error, Self.refusal), (VFSError.cancelled, .cancelled), (Another(), Self.unverified),
            (CancellationError(), Self.unverified),
        ] {
            let server = FTPSServer()
            try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
                await #expect(throws: expected) { _ = try await way.connect(to: tls) { _, _ in throw thrown } }
            }
            #expect(server.lines.map(\.text) == way.linesBeforeTLS)
        }
    }

    @Test func aChainWithoutACertificateIsRefused() {
        #expect(throws: Self.unverified) { _ = try TLSSession.der([]) }
    }

    /// Without a verifier NIOSSL would accept this certificate unseen.
    @Test(arguments: LoginWay.all)
    func aConfigurationThatTrustsEverybodyStillAsks(way: LoginWay) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            await #expect(throws: Self.refusal) {
                _ = try await way.connect(to: tls, verification: .none) { _, _ in throw Self.refusal }
            }
        }
        #expect(server.lines.map(\.text) == way.linesBeforeTLS)
    }

    @Test(arguments: LoginWay.all)
    func anAcceptedHostNameMismatchConnects(way: LoginWay) async throws {
        let server = FTPSServer()
        try await server.run(
            isImplicit: way.isImplicit, version: way.version, certificateNames: "DNS:other.example"
        ) { tls in
            let session = try await way.connect(to: tls, verification: .fullVerification) { _, _ in }
            await session.disconnect()
        }
    }

    /// No common version of TLS.
    @Test(arguments: LoginWay.all.filter { $0.version == .tlsv12 })
    func aHandshakeThatFailsBeforeTheCertificateAsksNobody(way: LoginWay) async throws {
        let server = FTPSServer()
        let uses = Recorder<CertificateUse>()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            await #expect(throws: VFSError.certificateRejected(reason: "TLS version")) {
                _ = try await way.connect(to: tls, minimum: .tlsv13, verify: acceptingVerifier(uses))
            }
        }
        #expect(uses.values.isEmpty)
        #expect(server.lines.map(\.text) == way.linesBeforeTLS)
    }

    // MARK: - The time of the question

    /// While the verifier runs, no limit runs either, so neither the greeting nor the reply to a command is waited for.
    @Test(arguments: LoginWay.all)
    func theTimeOfTheQuestionDoesNotCountAndNothingIsSentInIt(way: LoginWay) async throws {
        let clock = ManualClock()
        let server = FTPSServer()
        let isAsked = Flag()
        let mayAnswer = Flag()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let connecting = Task {
                try await way.connect(to: tls, clock: clock) { _, _ in
                    isAsked.set()
                    while !mayAnswer.isSet { try await Task.sleep(for: .milliseconds(1)) }
                }
            }
            try await waitUntil { isAsked.isSet }
            #expect(clock.sleeperCount == 0)
            clock.advance(by: .seconds(600))
            try await Task.sleep(for: .milliseconds(50))
            #expect(clock.sleeperCount == 0)
            #expect(server.lines.map(\.text) == way.linesBeforeTLS)
            mayAnswer.set()
            await (try connecting.value).disconnect()
        }
    }

    /// The part of the handshake before the certificate. The server reads the first message and says nothing.
    @Test func aSilentServerBeforeTheCertificateTimesOut() async throws {
        let clock = ManualClock()
        let silence = Flag()
        silence.set()
        let uses = Recorder<CertificateUse>()
        let way = LoginWay(isImplicit: true, version: .tlsv13)
        try await FTPSServer().run(isImplicit: true, silence: silence) { tls in
            let connecting = Task { try await way.connect(to: tls, clock: clock, verify: acceptingVerifier(uses)) }
            await clock.waitForSleeper()
            clock.advance(by: .seconds(20))
            await #expect(throws: VFSError.timedOut) { _ = try await connecting.value }
        }
        #expect(uses.values.isEmpty)
    }

    /// In TLS 1.2 the server ends the handshake after the decision. What was left of the limit goes on.
    @Test func aSilentServerAfterTheDecisionTimesOut() async throws {
        let clock = ManualClock()
        let silence = Flag()
        let server = FTPSServer()
        let way = LoginWay(isImplicit: true, version: .tlsv12)
        try await server.run(isImplicit: true, version: .tlsv12, silence: silence) { tls in
            let connecting = Task {
                try await way.connect(to: tls, clock: clock) { _, _ in
                    silence.set()
                    clock.advance(by: .seconds(600))
                }
            }
            try await waitUntil { silence.isSet && clock.sleeperCount == 1 }
            #expect(clock.sleeps == [.seconds(20)])
            clock.advance(by: .seconds(20))
            await #expect(throws: VFSError.timedOut) { _ = try await connecting.value }
        }
        #expect(server.lines.isEmpty)
    }

    // MARK: - The end during the question

    @Test(arguments: LoginWay.all)
    func cancellationEndsTheQuestion(way: LoginWay) async throws {
        let server = FTPSServer()
        let isAsked = Flag()
        let isCancelled = Flag()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let connecting = Task {
                try await way.connect(to: tls) { _, _ in
                    isAsked.set()
                    try await waitForCancellation(isCancelled)
                }
            }
            try await waitUntil { isAsked.isSet }
            connecting.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await connecting.value }
            try await waitUntil { isCancelled.isSet }
        }
        #expect(server.lines.map(\.text) == way.linesBeforeTLS)
    }

    /// The verifier ignores that it is cancelled and accepts.
    @Test(arguments: LoginWay.all)
    func aLateAnswerDoesNothing(way: LoginWay) async throws {
        let server = FTPSServer()
        let isAsked = Flag()
        let hasAnswered = Flag()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let connecting = Task {
                try await way.connect(to: tls) { _, _ in
                    isAsked.set()
                    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
                    hasAnswered.set()
                }
            }
            try await waitUntil { isAsked.isSet }
            connecting.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await connecting.value }
            try await waitUntil { hasAnswered.isSet }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(server.lines.map(\.text) == way.linesBeforeTLS)
    }

    @Test(arguments: LoginWay.all)
    func aLostConnectionEndsTheQuestion(way: LoginWay) async throws {
        let server = FTPSServer()
        let isCancelled = Flag()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            await #expect(throws: VFSError.connectionLost) {
                _ = try await way.connect(to: tls) { _, _ in
                    server.closeConnections()
                    try await waitForCancellation(isCancelled)
                }
            }
            try await waitUntil { isCancelled.isSet }
        }
    }

    // MARK: - Reconnection

    @Test(arguments: LoginWay.all)
    func aReconnectionSaysThatItIsOne(way: LoginWay) async throws {
        let server = FTPSServer()
        let uses = Recorder<CertificateUse>()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let session = try await way.connect(to: tls, verify: acceptingVerifier(uses))
            for _ in 1...2 {
                try await session.takeTurn()
                try await session.reconnect()
                await session.endTurn()
            }
            await session.disconnect()
        }
        #expect(uses.values == [.control, .reconnection, .reconnection])
    }

    @Test(arguments: LoginWay.all)
    func aRefusedReconnectionClosesTheSession(way: LoginWay) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let session = try await way.connect(to: tls) { _, use in
                if use == .reconnection { throw Self.refusal }
            }
            try await session.takeTurn()
            await #expect(throws: Self.refusal) { try await session.reconnect() }
            await session.endTurn()
            await #expect(throws: VFSError.connectionLost) { _ = try await session.dataTLS() }
            // The first error of a control connection stays.
            await #expect(throws: Self.refusal) { _ = try await session.command(CommandLine("NOOP")) }
        }
        #expect(server.linesByConnection.count == 2)
        #expect(server.linesByConnection.last?.map(\.text) == way.linesBeforeTLS)
    }

    @Test(arguments: LoginWay.all)
    func disconnectEndsTheQuestionOfAReconnection(way: LoginWay) async throws {
        let server = FTPSServer()
        let isAsked = Flag()
        let isCancelled = Flag()
        try await server.run(isImplicit: way.isImplicit, version: way.version) { tls in
            let session = try await way.connect(to: tls) { _, use in
                guard use == .reconnection else { return }
                isAsked.set()
                try await waitForCancellation(isCancelled)
            }
            try await session.takeTurn()
            let reconnecting = Task { try await session.reconnect() }
            try await waitUntil { isAsked.isSet }
            await session.disconnect()
            await #expect(throws: VFSError.connectionLost) { try await reconnecting.value }
            try await waitUntil { isCancelled.isSet }
            await session.endTurn()
        }
        #expect(server.linesByConnection.last?.map(\.text) == way.linesBeforeTLS)
    }
}

/// A kind of login over FTPS.
struct LoginWay: Sendable, CustomTestStringConvertible {
    let isImplicit: Bool
    let version: TLSVersion

    static let all = [false, true].flatMap { isImplicit in
        [TLSVersion.tlsv12, .tlsv13].map { LoginWay(isImplicit: isImplicit, version: $0) }
    }

    /// What the server gets before it has shown its certificate.
    var linesBeforeTLS: [String] { isImplicit ? [] : ["AUTH TLS"] }
    var testDescription: String { "\(isImplicit ? "implicit" : "explicit"), \(version)" }

    /// Logs in as `demo` and trusts no root.
    func connect(
        to server: TLSServer, verification: CertificateVerification = .fullVerification, minimum: TLSVersion = .tlsv12,
        clock: any Clock<Duration> = SuspendingClock(), verify: @escaping CertificateVerifier
    ) async throws -> FTPSession {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([])
        configuration.certificateVerification = verification
        configuration.minimumTLSVersion = minimum
        let usedConfiguration = configuration
        return try await FTPSession.connect(
            to: spec(isImplicit ? .ftpsImplicit : .ftpsExplicit, port: UInt16(server.port)),
            makeTLSConfiguration: { usedConfiguration }, verifyCertificate: verify,
            needCredential: { _ in Secret(bytes: "secret".utf8) }, clock: clock)
    }
}
