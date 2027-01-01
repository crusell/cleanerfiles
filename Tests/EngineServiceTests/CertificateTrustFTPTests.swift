import CryptoKit
import EngineProtocol
import FTPBackend
import Foundation
import Synchronization
import Testing
import VFS

@testable import EngineService

/// The check of an FTPS session, as its backend calls it.
extension Unit_Engine_CertificateTrust {
    /// How a leaf can be let through.
    enum Way: CaseIterable, Sendable {
        case system, pin, user
    }

    @Test func ftpControlAsksAndHonoursTheAnswer() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let ftp = FTPTrust([.untrustedIssuer])
        let verify = ftp.trust.ftpVerifier(prompts: ftp.prompts())
        await expectFTPRefusal { try await ftp.show(leaf, .control, to: verify, answer: .cancel) }
        await expectFTPRefusal { try await ftp.show(leaf, .data, to: verify) }
        try await ftp.show(leaf, .control, to: verify, answer: .accept)
        #expect(ftp.requestCount == 2)
    }

    /// The whole chain, leaf first.
    @Test func ftpHandsOverTheWholeChain() async throws {
        let made = try await TestCertificates.made()
        let ftp = FTPTrust()
        let chain = [made.selfSigned, made.otherSelfSigned]
        try await ftp.trust.ftpVerifier(prompts: nil)(chain.map { [UInt8]($0) }, .control)
        #expect(ftp.evaluation.chains == [chain])
    }

    /// A further session of a link that stands.
    @Test func ftpControlWithoutPromptsRefusesANewLeaf() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let ftp = FTPTrust([.untrustedIssuer])
        let verify = ftp.trust.ftpVerifier(prompts: nil)
        await expectFTPRefusal { try await ftp.show(leaf, .control, to: verify) }
        #expect(ftp.app.log.values.isEmpty)
    }

    @Test func ftpControlInAReconnectionOfThePoolRefuses() async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let ftp = FTPTrust([.untrustedIssuer])
        let prompts = ftp.prompts(isReconnection: true)
        let verify = ftp.trust.ftpVerifier(prompts: prompts)
        await expectFTPRefusal { try await ftp.show(leaf, .control, to: verify) }
        #expect(prompts.trustRefusal != nil)
        #expect(ftp.app.log.values.isEmpty)
    }

    /// The prompts of the first login could still ask.
    @Test func ftpReconnectionRefusesANewLeafWithoutAQuestion() async throws {
        let made = try await TestCertificates.made()
        let ftp = FTPTrust()
        let verify = ftp.trust.ftpVerifier(prompts: ftp.prompts())
        try await ftp.show(made.selfSigned, .control, to: verify)
        ftp.evaluation.failures = [.untrustedIssuer]
        await expectFTPRefusal { try await ftp.show(made.otherSelfSigned, .reconnection, to: verify) }
        #expect(ftp.app.log.values.isEmpty)
    }

    @Test(arguments: Way.allCases)
    func ftpReconnectionPassesForALeafThatIsKnown(way: Way) async throws {
        let leaf = try await TestCertificates.made().selfSigned
        let ftp = FTPTrust(way, leaf)
        let verify = ftp.trust.ftpVerifier(prompts: ftp.prompts())
        // The system and the pin need no login before.
        if way == .user { try await ftp.show(leaf, .control, to: verify, answer: .accept) }
        try await ftp.show(leaf, .reconnection, to: verify)
        #expect(ftp.requestCount == (way == .user ? 1 : 0))
    }

    @Test(arguments: Way.allCases)
    func ftpDataPassesOnlyForALeafThatWasLetThrough(way: Way) async throws {
        let made = try await TestCertificates.made()
        let leaf = made.selfSigned
        let ftp = FTPTrust(way, leaf)
        let verify = ftp.trust.ftpVerifier(prompts: ftp.prompts())
        if way == .user {
            try await ftp.show(leaf, .control, to: verify, answer: .accept)
        } else {
            try await ftp.show(leaf, .control, to: verify)
        }
        let requests = ftp.requestCount
        try await ftp.show(leaf, .data, to: verify)
        await expectFTPRefusal { try await ftp.show(made.otherSelfSigned, .data, to: verify) }
        #expect(ftp.evaluation.chains.count == 1)
        #expect(ftp.requestCount == requests)
    }

    private func expectFTPRefusal(
        sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
    ) async {
        let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) { try await body() }
        guard case .certificateRejected = error else {
            Issue.record("Not certificateRejected: \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
    }
}

/// One link, its app and what the system says about certificates.
private struct FTPTrust {
    final class Evaluation: Sendable {
        private let state: Mutex<(failures: Set<CertificateFailure>, chains: [[Data]])>

        init(_ failures: Set<CertificateFailure>) { state = Mutex((failures, [])) }

        var failures: Set<CertificateFailure> {
            get { state.withLock { $0.failures } }
            set { state.withLock { $0.failures = newValue } }
        }
        /// Every chain that was evaluated.
        var chains: [[Data]] { state.withLock { $0.chains } }

        func evaluate(_ chain: [Data]) -> CertificateEvaluation {
            state.withLock {
                $0.chains.append(chain)
                return CertificateEvaluation(failures: $0.failures, chain: [])
            }
        }
    }

    private let connection = ConnectionID()
    let app = AppDouble()
    let evaluation: Evaluation
    let trust: CertificateTrust

    init(_ failures: Set<CertificateFailure> = [], pin: Data? = nil) {
        let evaluation = Evaluation(failures)
        self.evaluation = evaluation
        trust = CertificateTrust(
            connection: connection, host: TestCertificates.host, port: 21, pin: pin,
            evaluate: { chain, _ in evaluation.evaluate(chain) })
    }

    init(_ way: Unit_Engine_CertificateTrust.Way, _ leaf: Data) {
        self.init(way == .system ? [] : [.untrustedIssuer], pin: way == .pin ? Data(SHA256.hash(data: leaf)) : nil)
    }

    var requestCount: Int { app.log.values.count(where: \.isRequest) }

    func prompts(isReconnection: Bool = false) -> ConnectionPrompts {
        ConnectionPrompts(
            connection: connection, broker: PromptBroker(transport: app), isReconnection: isReconnection
        ) { _ in }
    }

    /// Shows `leaf` to the check. A question gets `answer`; without one it fails, so that a question that should not come
    /// fails the test instead of stopping it.
    func show(
        _ leaf: Data, _ use: CertificateUse, to verify: CertificateVerifier, answer: CertificateDecision? = nil
    ) async throws {
        let earlier = app.log.values.count
        let user = Task { [app] in
            while !Task.isCancelled {
                for case .request(let id, _) in app.log.values.dropFirst(earlier) {
                    if let answer { try app.answer(id, answer) } else { app.fail(id) }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { user.cancel() }
        try await verify([[UInt8](leaf)], use)
    }
}
