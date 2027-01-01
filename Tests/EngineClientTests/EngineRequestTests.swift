import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

/// Answers at once, or not before its task is cancelled.
struct HandlerDouble: EngineRequestHandler {
    var waits = false
    let started = Recorder<Bool>()
    let cancelled = Recorder<Bool>()

    func needCredential(_ request: CredentialRequest) async -> CredentialReply {
        await wait()
        return .secret(Secret(bytes: request.prompt.utf8))
    }

    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
        await wait()
        return .replace
    }

    func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision {
        await wait()
        return .accept
    }

    private func wait() async {
        started.append(true)
        guard waits else { return }
        try? await Task.sleep(for: .seconds(600))
        cancelled.append(Task.isCancelled)
    }
}

/// The questions of the engine, as the app's side answers them.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_EngineRequests {
    private static let connection = ConnectionID()
    private static let credential = EngineRequest.needCredential(
        CredentialRequest(kind: .password, fileSystem: .connection(connection), prompt: "canary"))
    private static let hostKey = EngineRequest.confirmHostKey(
        HostKeyRequest(
            connection: connection, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
            state: .unknown))
    private static let certificate = EngineRequest.confirmCertificate(
        CertificateRequest(
            connection: connection, host: "example.org", port: 443, chain: [], problem: .untrustedIssuer))

    @Test func eachQuestionGetsTheAnswerOfItsKind() async throws {
        let (session, channel) = try ChannelDouble.connect()
        defer { session.close() }
        guard case .credential(.secret(let secret)) = await answer(channel, Self.credential) else {
            Issue.record("No secret")
            return
        }
        #expect(secret.withUnsafeBytes { Data($0) } == Data("canary".utf8))
        guard case .hostKey(.replace) = await answer(channel, Self.hostKey) else {
            Issue.record("No decision for the host key")
            return
        }
        guard case .certificate(.accept) = await answer(channel, Self.certificate) else {
            Issue.record("No decision for the certificate")
            return
        }
    }

    enum End: CaseIterable { case event, close, interruption }

    /// The answer is still given, because XPC ends a session only when nothing is outstanding.
    @Test(arguments: End.allCases)
    func aVoidQuestionCancelsItsHandlerAndIsAnswered(_ end: End) async throws {
        let handler = HandlerDouble(waits: true)
        let events = Recorder<EngineEvent>()
        let (session, channel) = try ChannelDouble.connect(handler: handler, onEvent: { events.append($0) })
        let id = RequestID()
        let (answers, sink) = AsyncStream.makeStream(of: Void.self)
        channel.ask(Self.hostKey, id: id) { _ in sink.yield() }
        try await waitUntil { !handler.started.values.isEmpty }

        channel.send(.requestCancelled(RequestID()))  // another question
        #expect(handler.cancelled.values.isEmpty)
        switch end {
        case .event: channel.send(.requestCancelled(id))
        case .close: session.close()
        case .interruption: channel.interrupt()
        }
        await answers.first { true }
        #expect(handler.cancelled.values == [true])
        #expect(events.values.isEmpty, "The handler is told, and nobody else")
    }

    @Test func theSecretOfAVoidQuestionIsNotSent() async throws {
        let (session, channel) = try ChannelDouble.connect(handler: HandlerDouble(waits: true))
        session.close()
        guard case .credential(.cancelled) = await answer(channel, Self.credential) else {
            Issue.record("A secret was sent for a question that is void")
            return
        }
    }

    @Test func aQuestionAfterTheEndIsVoidAtOnce() async throws {
        let handler = HandlerDouble(waits: true)
        let (session, channel) = try ChannelDouble.connect(handler: handler)
        session.close()
        _ = await answer(channel, Self.hostKey)
        #expect(handler.cancelled.values == [true])
    }

    /// The waiter traps when there are two answers.
    private func answer(_ channel: ChannelDouble, _ request: EngineRequest) async -> EngineRequestAnswer {
        await cancellableWait(cancelled: .credential(.cancelled)) { waiter in
            channel.ask(request) { waiter.resume(returning: $0) }
        }
    }
}
