import EngineProtocol
import Foundation
import Security
import TestSupport
import Testing
import VFS
import XPC

@testable import EngineService

/// The real XPC types over an anonymous listener: the client and the engine are both this process.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_XPCPeer {
    #if DEBUG
        @Test func theDebugConnectionIsServed() async throws {
            let host = try Host()
            let client = try Client(host)
            defer { client.cancel() }
            #expect(try await client.ask(.hello(hello)) == .hello(HelloReply(processID: getpid())))

            let id = ConnectionID()
            let spec = DebugConnection.spec(id: id, fileCount: 2_500)
            #expect(try await client.ask(.connect(spec, certificatePin: nil)) == .done)

            let root = Location(fileSystem: .connection(id), path: .root)
            let last = try VFSPath.root.appending(DebugConnection.fileName(2_499))
            let location = Location(fileSystem: root.fileSystem, path: last)
            guard case .entry(let entry) = try await client.ask(.stat(location, followSymlinks: false)) else {
                Issue.record("No entry for the last file")
                return
            }
            #expect(entry.kind == .file)
            #expect(entry.name == last.components.last)

            let listing = RequestID()
            #expect(try await client.ask(.list(root, cursor: nil), id: listing) == .list(batchCount: 3))
            // The reply can overtake the last batches.
            try await until { client.batches.values.count == 3 }
            let batches = client.batches.values
            #expect(batches.map(\.entries.count) == [1_000, 1_000, 500])
            #expect(batches.allSatisfy { $0.requestID == listing })
            #expect(
                batches.flatMap(\.entries).map(\.name.raw)
                    == (0..<2_500).map { Data(DebugConnection.fileName($0).utf8) })
        }
    #endif

    @Test func anUnreadableMessageIsRefusedAndTheSessionStaysUsable() async throws {
        let host = try Host()
        let client = try Client(host)
        defer { client.cancel() }

        let request = RequestMessage(id: RequestID(), request: .hello(hello))
        let replies = [
            try await client.send(Envelope(protocolVersion: protocolVersion + 1, body: request)),
            try await client.send(Envelope(protocolVersion: protocolVersion, body: "secret detail")),
        ]
        for reply in replies {
            guard case .failure(.protocolViolation(let detail)) = reply else {
                Issue.record("The message was not refused: \(reply)")
                continue
            }
            #expect(!detail.contains("secret detail"))
        }
        #expect(replies[0] == replies[1], "The text is fixed")

        #expect(try await client.ask(.hello(hello)) == .hello(HelloReply(processID: getpid())))
    }

    /// The listener has no requirement here, so only the one on the accepted session can refuse the client.
    /// Without a team identifier this process is not from the same team as itself.
    @Test(
        .disabled(
            if: ownTeamIdentifier() != nil,
            "This test process is signed by a team, so the client and the engine are from the same team"))
    func theRequirementOfTheAcceptedSessionRefusesAnotherTeam() async throws {
        let host = try Host(requirement: .isFromSameTeam())
        let client = try Client(host)
        defer { client.cancel() }

        await #expect(throws: (any Error).self) { try await client.ask(.hello(hello)) }
        #expect(host.accepted.values.count == 1, "The listener let the client in")
        #expect(host.engine.hello == nil, "The message did not reach the engine")

        client.cancel()
        try await until { host.owner.peers.count == 0 }
    }

    @Test func aClientThatGoesAwayEndsItsSession() async throws {
        let started = Recorder<Bool>()
        let stopped = Recorder<Bool>()
        let backend = endlessBackend(started: started, stopped: stopped)
        let host = try Host()
        host.engine.backends.register(backend)
        let first = try Client(host)
        let second = try Client(host)
        defer {
            first.cancel()
            second.cancel()
        }
        _ = try await first.ask(.hello(hello))
        _ = try await second.ask(.hello(hello))
        #expect(host.owner.peers.count == 2)

        // `XPCSession.cancel` waits for pending replies, so this is how a request can outlive its client here.
        try first.sendWithoutReply(.stat(Location(fileSystem: backend.id, path: .root), followSymlinks: false))
        try await until { !started.values.isEmpty }
        first.cancel()
        try await until { host.owner.peers.count == 1 && !stopped.values.isEmpty }
        #expect(try await second.ask(.updateSettings(EngineSettings())) == .done)
        try await Task.sleep(for: Host.grace * 2)
        #expect(host.idleCalls.values.isEmpty, "One session was still open")

        second.cancel()
        try await until { host.owner.peers.count == 0 && !host.idleCalls.values.isEmpty }
        try await Task.sleep(for: Host.grace * 2)
        #expect(host.idleCalls.values.count == 1)
    }

    @Test func cancelAllEndsEverySession() async throws {
        let host = try Host()
        let client = try Client(host)
        defer { client.cancel() }
        _ = try await client.ask(.hello(hello))

        host.owner.peers.cancelAll()
        #expect(host.owner.peers.count == 0)
        // Cancelling is asynchronous: a message that is under way can still be answered.
        try await until { !client.cancellations.values.isEmpty }
        await #expect(throws: (any Error).self) { try await client.ask(.hello(hello)) }
    }

    /// The task that `cancelAll` cancels still replies, on a session that is already cancelled.
    @Test func aReplyAfterTheEndOfItsSessionIsHarmless() async throws {
        let started = Recorder<Bool>()
        let stopped = Recorder<Bool>()
        let backend = endlessBackend(started: started, stopped: stopped)
        let host = try Host()
        host.engine.backends.register(backend)
        let client = try Client(host)
        defer { client.cancel() }
        _ = try await client.ask(.hello(hello))

        async let reply = client.ask(.stat(Location(fileSystem: backend.id, path: .root), followSymlinks: false))
        try await until { !started.values.isEmpty }
        host.owner.peers.cancelAll()
        // XPC may still deliver the reply.
        do { #expect(try await reply == .failure(.cancelled)) } catch { #expect(!(error is CancellationError)) }
        try await until { !stopped.values.isEmpty }
        try await until { !client.cancellations.values.isEmpty }

        let next = try Client(host)
        defer { next.cancel() }
        #expect(try await next.ask(.hello(hello)) == .hello(HelloReply(processID: getpid())))
    }

    /// A peer and its `XPCSession` hold each other. The peer also holds the owner, and so the engine.
    @Test func aClosedSessionIsReleased() async throws {
        weak var engine: Engine?
        do {
            let host = try Host()
            engine = host.engine
            let client = try Client(host)
            defer { client.cancel() }
            _ = try await client.ask(.hello(hello))
            client.cancel()
            try await until { host.owner.peers.count == 0 }
        }
        try await until { engine == nil }
    }

    // MARK: helpers

    /// Its `stat` ends only when it is cancelled.
    private func endlessBackend(started: Recorder<Bool>, stopped: Recorder<Bool>) -> FaultyFileSystem {
        FaultyFileSystem(
            InMemoryFileSystem(id: .connection(ConnectionID())), faults: [.delay(.stat, by: .seconds(600))]
        ) { duration in
            started.append(true)
            do { try await Task.sleep(for: duration) } catch {
                stopped.append(true)
                throw error
            }
        }
    }

    private let hello = Hello(
        sshAuthSock: nil, supportDirectory: "/sent/support", cacheDirectory: "/sent/cache", settings: EngineSettings())

    /// Ends in the time limit of the suite when the condition does not come true.
    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private struct Envelope<Body: Encodable>: Encodable {
    var protocolVersion: Int
    var body: Body
}

private final class Host: Sendable {
    static let grace = Duration.milliseconds(200)

    let engine = Engine()
    let owner: SessionOwner
    let accepted = Recorder<Bool>()
    let idleCalls = Recorder<Bool>()
    let listener: XPCListener

    init(requirement: XPCPeerRequirement? = nil) throws {
        let owner = SessionOwner(engine: engine, requirement: requirement, grace: Self.grace) { [idleCalls] in
            idleCalls.append(true)
        }
        self.owner = owner
        listener = XPCListener { [accepted] request in
            accepted.append(true)
            return owner.accept(request)
        }
    }

    deinit { listener.cancel() }
}

/// `cancel` must be called before the last reference goes away.
private final class Client: Sendable {
    let batches = Recorder<ListingBatch>()
    let cancellations = Recorder<Bool>()
    /// Kept, because a message to a listener that is cancelled at that moment is sometimes never answered.
    private let host: Host
    private let session: XPCSession

    init(_ host: Host) throws {
        self.host = host
        session = try XPCSession(
            endpoint: host.listener.endpoint,
            incomingMessageHandler: { [batches] (message: XPCReceivedMessage) in
                if case .event(.listingBatch(let batch)) = try? message.decode(as: Message<EngineMessage>.self).body {
                    batches.append(batch)
                }
                return nil
            },
            cancellationHandler: { [cancellations] _ in cancellations.append(true) })
    }

    func ask(_ request: Request, id: RequestID = RequestID()) async throws -> Reply {
        try await send(Message(RequestMessage(id: id, request: request)))
    }

    /// A stream and not a continuation, so that the time limit can end a test that gets no reply.
    func send(_ message: some Encodable) async throws -> Reply {
        let (replies, continuation) = AsyncThrowingStream.makeStream(of: Reply.self)
        try session.send(message) { (result: Result<Message<Reply>, any Error>) in
            continuation.yield(with: result.map(\.body))
            continuation.finish()
        }
        for try await reply in replies { return reply }
        throw CancellationError()
    }

    func sendWithoutReply(_ request: Request) throws {
        try session.send(Message(RequestMessage(id: RequestID(), request: request)))
    }

    func cancel() { session.cancel(reason: "The test is over") }
}

/// nil when this process is signed ad hoc, as the test helper of Xcode 27 is.
private func ownTeamIdentifier() -> String? {
    var code: SecCode?
    var staticCode: SecStaticCode?
    var information: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
        SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
        SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
            == errSecSuccess
    else { return nil }
    return (information as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
}
