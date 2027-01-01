import Credentials
import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import AppCore
@testable import EngineService

/// FTP from the pools to a server in this process, and where it matters with the real transfer queue and the real
/// `PromptCoordinator`. The link on its own is in `Unit_Engine_FTPLink`.
@Suite(.tags(.ftp), .timeLimit(.minutes(3)))
struct Unit_Engine_FTPPool {
    @Test func oneQuestionKeepAliveAndNoPasswordAtTheEnd() async throws {
        try await serving { server in
            let answered = try await expectTheRulesOfTheFTPPool(server.endpoint())
            #expect(answered == [1, 1, 1, 1])
            #expect(server.record.connections.map(\.noops) == answered)
            #expect(server.record.connections.map(\.passes) == [1, 1, 1, 1])
        }
    }

    // MARK: Certificates

    @Test func aCertificateIsAskedAboutOnce() async throws {
        try await serving(.explicitTLS) { server in
            server.set { $0.files["/a"] = [1, 2, 3] }
            try await withFTPPool(server.endpoint()) { pool in
                func useEverySession() async throws {
                    #expect(try await pool.browse().entries(.root).map(\.name.display) == ["a"])
                    for transfer in try await pool.openTransfers(2) {
                        #expect(try await transfer.fileSystem.readAll(.named("a")) == Data([1, 2, 3]))
                    }
                }
                try await pool.connect()
                try await useEverySession()
                #expect(server.record.connections.count == 3)

                try await pool.lose(server)
                pool.clock.advance(by: .seconds(1))
                try await waitUntil { pool.states.last == .connected }
                try await useEverySession()
                #expect(pool.certificateQuestions == 1)
                #expect(pool.passwordQuestions == 1)
            }
        }
    }

    @Test func aChangedCertificateStopsAReconnection() async throws {
        try await serving(.explicitTLS) { server in
            try await withFTPPool(server.endpoint()) { pool in
                try await pool.connect()
                try await pool.lose(server)
                let changed = try await TestCertificate.changed()
                server.set { $0.certificate = changed }
                let connections = server.record.connections.count
                pool.clock.advance(by: .seconds(1))
                try await waitUntil {
                    if case .disconnected(.failed(.certificateRejected)) = pool.states.last { true } else { false }
                }
                #expect(pool.questions.count == 2)
                let later = server.record.connections.dropFirst(connections)
                #expect(later.count == 1)
                #expect(!later.flatMap(\.commands).contains("USER"))
            }
        }
    }

    /// The engine makes a new link then, which knows neither the certificate nor the password.
    @Test(arguments: [true, false])
    func afterAnIdleDisconnectNoSecondCertificateSheetAppears(isSaved: Bool) async throws {
        try await serving(.explicitTLS) { server in
            var settings = EngineSettings()
            settings.idleDisconnectSeconds = 5
            let endpoint = server.endpoint()
            let app = await CoordinatorApp(password: endpoint.password, remembers: isSaved)
            let pool = FTPPoolHarness(endpoint, transport: app, settings: settings)
            try await withCleanup {
                await app.answerRequests { [pools = pool.pools, broker = pool.broker] request in
                    guard case .connect(let spec, let pin) = request else {
                        throw VFSError.unsupported(operation: "test")
                    }
                    try await pools.connect(spec, certificatePin: pin, prompts: broker)()
                    return .done
                }
                try await app.coordinator.connect(endpoint.spec, isSaved: isSaved, origin: .window(app.window))
                #expect(await app.sheets == [.certificate, .password])
                if isSaved { try await waitUntil { app.keychain.items.count == 1 } }

                try await pool.clock.waitForSleep(.seconds(5))
                pool.clock.advance(by: .seconds(5))
                let connection = endpoint.spec.id
                try await waitUntil { await app.state(of: connection) == .disconnected(.idle) }

                try await withDeadline(.seconds(60)) { try await pool.stat() }
                try await waitUntil { await app.state(of: connection) == .connected }
                #expect(pool.links.values.count == 2)
                // The engine has asked again, and the app knew the answer.
                #expect(await app.certificateRequests == 2)
                // Nothing keeps the password of an ad-hoc connection, so the user types it again.
                #expect(await app.sheets == [.certificate, .password] + (isSaved ? [] : [.password]))
                #expect(app.keychain.items.count == (isSaved ? 1 : 0))
            } cleanup: {
                await pool.disconnect()
                await app.stop()
            }
        }
    }

    @Test func aRefusedAUTHTLSSendsNoLogin() async throws {
        try await serving(.explicitTLS) { server in
            server.set { $0.refusesAuthTLS = true }
            try await withFTPPool(server.endpoint()) { pool in
                let error = VFSError.unsupported(operation: "AUTH TLS")
                await #expect(throws: error) { try await pool.beginConnect().value }
                #expect(pool.states == [.connecting, .disconnected(.failed(error))])
                #expect(pool.questions.isEmpty)
                let commands = server.record.commands
                #expect(commands.contains("AUTH"))
                #expect(!commands.contains("USER") && !commands.contains("PASS"))
            }
        }
    }

    // MARK: Transfers

    @Test(arguments: [FTPPoolServer.Mode.plain, .explicitTLS])
    func theRetryOfACutUploadHasANewSession(_ mode: FTPPoolServer.Mode) async throws {
        try await serving(mode) { server in
            let content = SeededContent(seed: 5).bytes(at: 0, count: 300_000)
            server.set { $0.cutsUploadAfter = 100_000 }
            try await withFTPPool(server.endpoint()) { pool in
                try await pool.local.writeFile(.named("up"), content)
                try await pool.connect()
                let questions = pool.questions.count
                try await pool.withQueue { queue in
                    let job = try await queue.submit(
                        FTPPoolHarness.copy(.named("up"), of: .local, to: .root, of: pool.id))
                    try await pool.clock.waitForSleep(.seconds(1))
                    let waiting = try #require(try await queue.items(of: job, page: 0).items.first)
                    #expect(waiting.state == .retryWait)
                    #expect(waiting.lastError == .connectionLost)
                    // The one that was cut. The browse session stays.
                    try await waitUntil { server.record.connections.map(\.isOpen) == [true, false] }

                    pool.clock.advance(by: .seconds(1))
                    try await waitUntil { try await queue.jobs().first { $0.id == job }?.state == .completed }
                }
                #expect(server.files == ["/up": Array(content)])
                #expect(server.record.connections.map { $0.commands.contains("STOR") } == [false, true, true])
                #expect(pool.questions.count == questions)
                #expect(pool.states == [.connecting, .connected])
            }
        }
    }

    @Test(arguments: [4, 1])
    func aCopyWithinTheConnectionHasTwoSessions(limit: Int) async throws {
        try await serving { server in
            let content = Array(SeededContent(seed: 6).bytes(at: 0, count: 300_000))
            server.set {
                $0.folders = ["/", "/from", "/to"]
                $0.files["/from/file"] = content
            }
            try await withFTPPool(server.endpoint { $0.maxTransferSessions = limit }) { pool in
                try await pool.connect()
                try await pool.withQueue { queue in
                    let job = try await queue.submit(
                        FTPPoolHarness.copy(
                            VFSPath.named("from").appending("file"), of: pool.id, to: .named("to"), of: pool.id))
                    try await waitUntil { try await queue.jobs().first { $0.id == job }?.state.isTerminal == true }
                    #expect(try await queue.jobs().first { $0.id == job }?.state == .completed)
                }
                #expect(server.files == ["/from/file": content, "/to/file": content])
                // The browse session, and two for the copy.
                let connections = server.record.connections
                #expect(connections.count == 3)
                let readers = connections.indices.filter { connections[$0].commands.contains("RETR") }
                let writers = connections.indices.filter { connections[$0].commands.contains("STOR") }
                #expect(readers.count == 1 && writers.count == 1)
                #expect(Set(readers + writers) == [1, 2])
                #expect(pool.questions.count == 1)
                #expect(pool.pools.status(of: pool.id).transferSlots == limit)
            }
        }
    }

    // MARK: Options

    @Test func theEncodingAndTheTimeZoneReachAListing() async throws {
        try await serving { server in
            let name = Array("caf".utf8) + [0xE9]
            server.set {
                $0.rawListing = Array("06-15-26  11:30PM                    3 ".utf8) + name + [13, 10]
            }
            let endpoint = server.endpoint {
                var options = FTPOptions()
                options.encoding = .latin1
                options.serverTimeZone = "Asia/Tokyo"
                $0.options = .ftp(options)
            }
            try await withFTPPool(endpoint) { pool in
                try await pool.connect()
                let entry = try #require(try await pool.browse().entries(.root).first)
                #expect(entry.name.raw == Data(name))
                #expect(entry.name.display == "café")
                // Nine hours before the time of the listing.
                let expected = try Date("2026-06-15T14:30:00Z", strategy: .iso8601)
                #expect(entry.modified?.seconds == Int64(expected.timeIntervalSince1970))
            }
        }
    }

    // MARK: Helpers

    private func serving(
        _ mode: FTPPoolServer.Mode = .plain, _ body: (FTPPoolServer) async throws -> Void
    ) async throws {
        let server = try await FTPPoolServer(mode: mode)
        try await withCleanup {
            try await body(server)
        } cleanup: {
            await server.stop()
        }
    }
}

/// The app at the other end of a session, with the real models and a user who accepts every certificate and types the
/// password.
@MainActor
private final class CoordinatorApp: EngineTransport {
    enum Sheet: Equatable { case certificate, password, other }

    let window = WindowID()
    nonisolated let keychain = InMemoryKeychain()
    let coordinator: PromptCoordinator
    /// Every sheet that the window has shown.
    private(set) var sheets: [Sheet] = []
    private(set) var certificateRequests = 0
    private let router: EngineEventRouter
    /// What the engine has sent, in its order.
    private nonisolated let inbox: AsyncStream<@MainActor @Sendable (CoordinatorApp) -> Void>.Continuation
    private var replies: [RequestID: Task<Void, Never>] = [:]
    private var work: [Task<Void, Never>] = []

    init(password: String, remembers: Bool) {
        let connections = ConnectionStates()
        coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: connections, credentials: CredentialStore(keychain: keychain))
        router = EngineEventRouter(connections: connections) { [] }
        coordinator.prompts.windowOpened(window)
        let (messages, inbox) = AsyncStream.makeStream(of: (@MainActor @Sendable (CoordinatorApp) -> Void).self)
        self.inbox = inbox
        work = [
            Task { [weak self] in
                for await message in messages {
                    guard let self else { return }
                    message(self)
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    self?.answerSheet(password, remembers)
                    try? await Task.sleep(for: .milliseconds(5))
                }
            },
        ]
    }

    func stop() {
        for task in work + replies.values { task.cancel() }
        inbox.finish()
    }

    func answerRequests(_ send: @escaping @Sendable (Request) async throws -> Reply) { coordinator.send = send }

    func state(of connection: ConnectionID) -> ConnectionState? { coordinator.connections.states[connection] }

    private func answerSheet(_ password: String, _ remembers: Bool) {
        let prompts = coordinator.prompts
        // The user clicks Review.
        if let waiting = prompts.background.first { prompts.review(waiting.id, in: window) }
        guard let prompt = prompts.prompt(in: window) else { return }
        switch prompt.content {
        case .request(.certificate):
            sheets.append(.certificate)
            prompts.answer(prompt.id, with: .certificate(.accept))
        case .request(.credential):
            sheets.append(.password)
            prompts.answer(prompt.id, with: .credential(Secret(bytes: password.utf8), remember: remembers))
        default:
            sheets.append(.other)
            prompts.answer(prompt.id, with: .cancel)
        }
    }

    // MARK: EngineTransport

    nonisolated func send(_ message: EngineMessage) {
        guard case .event(let event) = message else { return }
        inbox.yield { app in
            if case .requestCancelled(let id) = event {
                app.replies[id]?.cancel()
            } else {
                app.router.receive(.event(event))
            }
        }
    }

    nonisolated func ask<Answer: Codable & Sendable>(
        _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void
    ) {
        inbox.yield { app in
            if case .confirmCertificate = request { app.certificateRequests += 1 }
            app.replies[id] = Task {
                let answer: Any =
                    switch request {
                    case .needCredential(let request): await app.coordinator.needCredential(request)
                    case .confirmHostKey(let request): await app.coordinator.confirmHostKey(request)
                    case .confirmCertificate(let request): await app.coordinator.confirmCertificate(request)
                    }
                reply(Result { try #require(answer as? Answer) })
            }
        }
    }
}
