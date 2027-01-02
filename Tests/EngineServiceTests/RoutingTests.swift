import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(1)))
struct Unit_Engine_Routing {
    private let transport = TransportDouble()
    private let engine = EngineFixture.current!.makeEngine()
    private let session: EngineSession
    private let hello: Hello

    init() {
        hello = EngineFixture.current!.hello()
        session = engine.makeSession(transport: transport)
    }

    // MARK: hello and settings

    @Test func aRequestBeforeHelloIsRejected() async throws {
        let backend = InMemoryFileSystem(id: .connection(ConnectionID()))
        engine.backends.register(backend)

        for request: Request in [
            .list(root(backend.id), cursor: nil), .updateSettings(EngineSettings()), .cancelRequest(RequestID()),
            .listJobs,
        ] {
            guard case .failure(.protocolViolation) = await ask(request) else {
                Issue.record("\(request) was not rejected")
                continue
            }
        }
        #expect(transport.batches.isEmpty)
        #expect(engine.hello == nil)
    }

    @Test func helloOfOneSessionDoesNotOpenAnother() async throws {
        await sayHello()
        let other = engine.makeSession(transport: TransportDouble())

        guard case .failure(.protocolViolation) = await ask(.listJobs, on: other) else {
            Issue.record("The second session was open without a hello")
            return
        }
    }

    @Test func helloIsAnsweredWithTheProcessID() async throws {
        #expect(await ask(.hello(hello)) == .hello(HelloReply(processID: getpid())))
    }

    /// The engine must take these values from `hello` and never from the environment it inherited.
    @Test func theEngineKnowsOnlyTheValuesOfHello() async throws {
        let inherited = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        var hello = hello
        hello.sshAuthSock = (inherited ?? "") + "/sent-with-hello"

        #expect(engine.hello == nil)
        _ = await ask(.hello(hello))
        #expect(engine.hello == hello)

        hello.sshAuthSock = nil
        _ = await ask(.hello(hello))
        #expect(engine.hello == hello)
    }

    @Test func updateSettingsReplacesOnlyTheSettings() async throws {
        await sayHello()
        var settings = EngineSettings()
        settings.runningItems = 7
        settings.speedLimit = 1_000

        #expect(await ask(.updateSettings(settings)) == .done)

        var expected = hello
        expected.settings = settings
        #expect(engine.hello == expected)
    }

    // MARK: list

    /// With 2,500 the whole folder is one batch of the backend.
    @Test(arguments: [1_000, 2_500])
    func aListingIsSentInBatchesOfUpTo1000(backendBatchSize: Int) async throws {
        let backend = InMemoryFileSystem(id: .connection(ConnectionID()), listBatchSize: backendBatchSize)
        for number in 0..<2_500 {
            try await backend.createDirectory(VFSPath.root.appending("folder \(number)"))
        }
        let expected = try await backend.entries(.root)
        engine.backends.register(backend)
        await sayHello()

        let id = RequestID()
        #expect(await ask(.list(root(backend.id), cursor: nil), id: id) == .list(batchCount: 3))

        #expect(transport.batches.map(\.entries.count) == [1_000, 1_000, 500])
        #expect(transport.batches.allSatisfy { $0.requestID == id })
        #expect(transport.batches.flatMap(\.entries) == expected)
        #expect(transport.log.values.last == .reply(.list(batchCount: 3)))
    }

    @Test func anEmptyDirectoryHasNoBatches() async throws {
        let backend = ListingDouble { $0.yield([]) }
        engine.backends.register(backend)
        await sayHello()

        #expect(await ask(.list(root(backend.id), cursor: nil)) == .list(batchCount: 0))
        #expect(transport.batches.isEmpty)
    }

    @Test func aSmallBatchIsSentBeforeTheListingGoesOn() async throws {
        let backend = ListingDouble { [transport] listing in
            listing.yield(Self.entries(3))
            // Ends in the time limit of the suite when the engine holds the batch back.
            while transport.batches.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
            listing.yield(Self.entries(2))
        }
        engine.backends.register(backend)
        await sayHello()

        #expect(await ask(.list(root(backend.id), cursor: nil)) == .list(batchCount: 2))
        #expect(transport.batches.map(\.entries.count) == [3, 2])
    }

    // MARK: cancelling

    @Test func cancellingAListingStopsItsBatches() async throws {
        let backend = ListingDouble.endless()
        engine.backends.register(backend)
        await sayHello()

        let id = RequestID()
        async let listing = ask(.list(root(backend.id), cursor: nil), id: id)
        while transport.batches.count < 3 { try await Task.sleep(for: .milliseconds(1)) }

        let clock = ContinuousClock()
        let start = clock.now
        #expect(await ask(.cancelRequest(id)) == .done)
        #expect(await listing == .failure(.cancelled))
        #expect(clock.now - start < .seconds(1))

        try await Task.sleep(for: .milliseconds(100))
        #expect(transport.log.values.last == .reply(.failure(.cancelled)))
        #expect(backend.stops.values.count == 1)
    }

    @Test func cancellingRightAfterTheRequestAlwaysFindsIt() async throws {
        let backend = ListingDouble.endless()
        engine.backends.register(backend)
        await sayHello()

        for _ in 0..<200 {
            let id = RequestID()
            let reply = await cancellableWait(cancelled: .done) { waiter in
                let list = Request.list(root(backend.id), cursor: nil)
                session.receive(RequestMessage(id: id, request: list)) { waiter.resume(returning: $0) }
                session.receive(RequestMessage(id: RequestID(), request: .cancelRequest(id))) { _ in }
            }
            #expect(reply == .failure(.cancelled))
        }
    }

    @Test func cancellingAnUnknownRequestIsDone() async throws {
        await sayHello()
        #expect(await ask(.cancelRequest(RequestID())) == .done)
    }

    @Test func endStopsARunningListing() async throws {
        let backend = ListingDouble.endless()
        engine.backends.register(backend)
        await sayHello()

        async let listing = ask(.list(root(backend.id), cursor: nil))
        while transport.batches.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        session.end()

        #expect(await listing == .failure(.cancelled))
        // A request that was on its way must not start work that nothing stops.
        #expect(await ask(.list(root(backend.id), cursor: nil)) == .failure(.cancelled))
    }

    // MARK: request ids

    /// An id is refused while its request runs, so an id that works again was removed.
    @Test func aRequestThatFinishesAtOnceIsForgotten() async throws {
        let backend = InMemoryFileSystem(id: .connection(ConnectionID()))
        engine.backends.register(backend)
        await sayHello()

        let id = RequestID()
        let expected = try await backend.capabilities(at: .root)
        for _ in 0..<200 {
            #expect(await ask(.capabilities(root(backend.id)), id: id) == .capabilities(expected))
        }
    }

    @Test func theIDOfARunningRequestIsRefused() async throws {
        let backend = ListingDouble.endless()
        engine.backends.register(backend)
        await sayHello()

        let id = RequestID()
        async let listing = ask(.list(root(backend.id), cursor: nil), id: id)
        while transport.batches.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        guard case .failure(.protocolViolation) = await ask(.stat(root(backend.id), followSymlinks: true), id: id)
        else {
            Issue.record("The second request with the same id was accepted")
            return
        }

        #expect(await ask(.cancelRequest(id)) == .done)
        #expect(await listing == .failure(.cancelled))
    }

    // MARK: the other requests

    @Test func statAndCapabilitiesReachTheBackend() async throws {
        let backend = InMemoryFileSystem(id: .connection(ConnectionID()))
        let path = try VFSPath.root.appending("folder")
        try await backend.createDirectory(path)
        engine.backends.register(backend)
        await sayHello()

        let location = Location(fileSystem: backend.id, path: path)
        let entry = try await backend.stat(path, followSymlinks: false)
        #expect(await ask(.stat(location, followSymlinks: false)) == .entry(entry))
        #expect(await ask(.capabilities(location)) == .capabilities(.inMemoryDefault))
    }

    @Test func theLocalFileSystemIsRegistered() async throws {
        await sayHello()
        guard case .entry(let entry) = await ask(.stat(root(.local), followSymlinks: true)) else {
            Issue.record("No entry for the root directory")
            return
        }
        #expect(entry.kind == .directory)
    }

    @Test func disconnectRemovesTheConnection() async throws {
        let server = FakeServer()
        engine.backends.register(.sftp) { _, context in try server.makeLink(pin: context.certificatePin) }
        await sayHello()
        let spec = ConnectionSpec(protocol: .sftp, host: "example.org")
        let id = spec.id
        #expect(await ask(.connect(spec, certificatePin: nil)) == .done)

        #expect(await ask(.capabilities(root(.connection(id)))) == .capabilities(.inMemoryDefault))
        #expect(await ask(.disconnect(id)) == .done)
        #expect(await ask(.capabilities(root(.connection(id)))) == .failure(.connectionLost))
    }

    @Test func aRequestWithoutImplementationIsUnsupported() async throws {
        await sayHello()
        let spec = ConnectionSpec(protocol: .sftp, host: "files.example.com")

        #expect(await ask(.connect(spec, certificatePin: nil)) == .failure(.unsupported(operation: "connect")))
        #expect(await ask(.recentLog(limit: 1)) == .failure(.unsupported(operation: "recentLog")))
    }

    @Test func aPageOfAnUnknownPlanIsAnError() async throws {
        await sayHello()
        #expect(await ask(.syncPlanPage(SyncPlanID(), page: 0)) == .failure(SyncPlanStore.unknownPlan))
    }

    @Test func makeNameReachesTheBackend() async throws {
        let backend = InMemoryFileSystem(id: .connection(ConnectionID()))
        engine.backends.register(backend)
        await sayHello()

        #expect(await ask(.makeName(backend.id, "Report é.txt")) == .name(FileName(raw: Data("Report é.txt".utf8))))
        guard case .failure(.nameInvalid) = await ask(.makeName(backend.id, "a/b")) else {
            Issue.record("A name with a slash was accepted")
            return
        }
        #expect(await ask(.makeName(.connection(ConnectionID()), "name")) == .failure(.connectionLost))
    }

    // Only debug builds have DebugConnection.
    #if DEBUG
        @Test func disconnectEndsAConnectThatWaitsForAnAnswer() async throws {
            await sayHello()
            let spec = DebugConnection.spec(DebugConnection.Setup(prompts: [.credential]))
            async let connect = ask(.connect(spec, certificatePin: nil))
            try await waitUntil { [transport] in transport.questionCount == 1 }
            #expect(await ask(.disconnect(ConnectionID())) == .done, "Another connection")
            #expect(!transport.log.values.contains(.reply(.failure(.cancelled))))
            #expect(await ask(.disconnect(spec.id)) == .done)
            #expect(await connect == .failure(.cancelled))
            #expect(await ask(.capabilities(root(.connection(spec.id)))) == .failure(.connectionLost))
        }

        /// They share one attempt, and so one question.
        @Test func disconnectEndsEveryConnectOfItsConnection() async throws {
            await sayHello()
            let spec = DebugConnection.spec(DebugConnection.Setup(prompts: [.credential]))
            let replies = Recorder<Reply>()
            for _ in 0..<2 {
                let connect = RequestMessage(id: RequestID(), request: .connect(spec, certificatePin: nil))
                session.receive(connect) { replies.append($0) }
            }
            try await waitUntil { [transport] in transport.questionCount == 1 }
            #expect(await ask(.disconnect(spec.id)) == .done)
            try await waitUntil { replies.values.count == 2 }
            #expect(replies.values == [.failure(.cancelled), .failure(.cancelled)])
            #expect(transport.questionCount == 1)
        }

        @Test func disconnectLeavesTheQuestionsOfOtherConnectionsAlone() async throws {
            let app = AppDouble()
            let session = EngineSession(engine: engine, transport: app)
            _ = await ask(.hello(hello), on: session)
            let kept = DebugConnection.spec(DebugConnection.Setup(prompts: [.credential]))
            let dropped = DebugConnection.spec(DebugConnection.Setup(prompts: [.credential]))
            async let keptReply = ask(.connect(kept, certificatePin: nil), on: session)
            let question = await app.nextQuestion()
            async let droppedReply = ask(.connect(dropped, certificatePin: nil), on: session)
            _ = await app.nextQuestion()

            #expect(await ask(.disconnect(dropped.id), on: session) == .done)
            #expect(await droppedReply == .failure(.cancelled))
            try app.answer(question.id, CredentialReply.secret(Secret(bytes: DebugConnection.password.utf8)))
            #expect(await keptReply == .done)
        }

        @Test func aCancelledConnectRegistersNothing() async throws {
            await sayHello()
            let spec = DebugConnection.spec(fileCount: 1)
            let id = RequestID()
            let replies = Recorder<Reply>()
            session.receive(RequestMessage(id: id, request: .connect(spec, certificatePin: nil))) {
                replies.append($0)
            }
            session.receive(RequestMessage(id: RequestID(), request: .cancelRequest(id))) { _ in }
            try await waitUntil { !replies.values.isEmpty }
            #expect(replies.values == [.failure(.cancelled)])
            #expect(await ask(.capabilities(root(.connection(spec.id)))) == .failure(.connectionLost))
        }

        @Test func cancellingADelayedListingStopsTheDebugConnection() async throws {
            await sayHello()
            let spec = DebugConnection.spec(DebugConnection.Setup(fileCount: 20_000, batchDelayMilliseconds: 50))
            #expect(await ask(.connect(spec, certificatePin: nil)) == .done)
            let location = root(.connection(spec.id))
            let counter = Location(
                fileSystem: location.fileSystem, path: try VFSPath.root.appending(DebugConnection.batchCounterName))
            func batchCount() async throws -> UInt64 {
                guard case .entry(let entry) = await ask(.stat(counter, followSymlinks: false)) else {
                    throw VFSError.notFound(counter.path)
                }
                return try #require(entry.size)
            }

            let id = RequestID()
            async let listing = ask(.list(location, cursor: nil), id: id)
            try await waitUntil { [transport] in !transport.batches.isEmpty }
            #expect(await ask(.cancelRequest(id)) == .done)
            let first = try await batchCount()
            try await Task.sleep(for: .milliseconds(300))  // a listing that went on would add about 6
            let second = try await batchCount()

            #expect(await listing == .failure(.cancelled))
            #expect(second - first <= 1)
            #expect(second < 20)
        }
    #endif

    @Test func errorsAreMappedToVFSError() async throws {
        struct Unexpected: Error {
            let detail = "secret detail"
        }
        await sayHello()

        func reply(to error: any Error) async -> Reply {
            let backend = ListingDouble { _ in throw error }
            engine.backends.register(backend)
            return await ask(.list(root(backend.id), cursor: nil))
        }
        #expect(await reply(to: VFSError.permissionDenied(.root)) == .failure(.permissionDenied(.root)))
        #expect(await reply(to: CancellationError()) == .failure(.cancelled))
        guard case .failure(.other(_, _, let message)) = await reply(to: Unexpected()) else {
            Issue.record("An unexpected error was not sent as `other`")
            return
        }
        #expect(!message.contains("secret detail"))
    }

    // MARK: helpers

    fileprivate static func entries(_ count: Int) -> [Entry] {
        (0..<count).map {
            Entry(name: FileName(raw: Data("file \($0)".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
        }
    }

    private func root(_ id: FileSystemID) -> Location {
        Location(fileSystem: id, path: .root)
    }

    private func sayHello() async {
        _ = await ask(.hello(hello))
    }

    /// The waiter traps when the engine replies twice.
    private func ask(_ request: Request, id: RequestID = RequestID(), on other: EngineSession? = nil) async -> Reply {
        await cancellableWait(cancelled: .failure(.cancelled)) { waiter in
            (other ?? session).receive(RequestMessage(id: id, request: request)) { [transport] reply in
                transport.log.append(.reply(reply))
                waiter.resume(returning: reply)
            }
        }
    }
}

/// Keeps the events and the replies in one list, so that their order can be checked.
private final class TransportDouble: EngineTransport {
    enum Item: Equatable {
        case message(EngineMessage)
        case reply(Reply)
    }

    let log = Recorder<Item>()

    var batches: [ListingBatch] {
        log.values.compactMap {
            if case .message(.event(.listingBatch(let batch))) = $0 { batch } else { nil }
        }
    }

    var questionCount: Int {
        log.values.count { if case .message(let message) = $0 { message.isRequest } else { false } }
    }

    func send(_ message: EngineMessage) { log.append(.message(message)) }

    /// Nobody answers.
    func ask<Answer: Codable & Sendable>(
        _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void
    ) {
        send(.request(id: id, request))
    }
}

/// A file system whose listing is written by the test.
private struct ListingDouble: FileSystem {
    typealias Listing = AsyncThrowingStream<[Entry], any Error>

    let id = FileSystemID.connection(ConnectionID())
    /// One value for each listing that was stopped from outside.
    let stops = Recorder<Bool>()
    private let produce: @Sendable (Listing.Continuation) async throws -> Void

    init(_ produce: @escaping @Sendable (Listing.Continuation) async throws -> Void) {
        self.produce = produce
    }

    static func endless() -> ListingDouble {
        ListingDouble { listing in
            let batch = Unit_Engine_Routing.entries(1)
            while true {
                listing.yield(batch)
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    func list(_ directory: VFSPath) -> Listing {
        Listing { continuation in
            let task = Task {
                do {
                    try await produce(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [stops] reason in
                if case .cancelled = reason { stops.append(true) }
                task.cancel()
            }
        }
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities { .inMemoryDefault }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry { throw VFSError.notFound(path) }
    func makeName(_ display: String) async throws -> FileName { throw unsupported }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource { throw unsupported }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink { throw unsupported }
    func createDirectory(_ path: VFSPath) async throws { throw unsupported }
    func remove(_ path: VFSPath) async throws { throw unsupported }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws { throw unsupported }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws { throw unsupported }

    private var unsupported: VFSError { .unsupported(operation: "listing only") }
}
