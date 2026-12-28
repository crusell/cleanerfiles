import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import EngineClient

/// Stands in for launchd and the engines it starts: every session of the client gets a channel of its own.
final class EngineDouble: Sendable {
    struct NotFound: Error {}

    static let hello = Hello(
        sshAuthSock: nil, supportDirectory: "/support", cacheDirectory: "/cache", settings: EngineSettings())

    private let made = Recorder<ChannelDouble>()
    private let (stream, sink) = AsyncStream.makeStream(of: ChannelDouble.self)
    private let isMissing = Atomic(false)
    private let expectedHello = Mutex(EngineDouble.hello)

    /// One for each session, in order.
    var channels: [ChannelDouble] { made.values }

    func client(clock: ManualClock = ManualClock()) -> EngineClient {
        EngineClient(hello: Self.hello, clock: clock) { [self] onEvent, onInterruption in
            if self.isMissing.load(ordering: .relaxed) { throw NotFound() }
            let (session, channel) = try ChannelDouble.connect(onEvent: onEvent, onInterruption: onInterruption)
            made.append(channel)
            sink.yield(channel)
            return session
        }
    }

    /// Waits for the next session and takes its `hello`. `processID` nil leaves that without an answer.
    func next(processID: Int32? = 1) async throws -> ChannelDouble {
        guard let channel = await stream.first(where: { _ in true }) else { throw CancellationError() }
        let message = try await channel.nextRequest()
        #expect(message.request == .hello(expectedHello.withLock { $0 }))
        if let processID { channel.answer(message.id, .hello(HelloReply(processID: processID))) }
        return channel
    }

    func expect(_ settings: EngineSettings) { expectedHello.withLock { $0.settings = settings } }

    func setMissing(_ value: Bool) { isMissing.store(value, ordering: .relaxed) }
}

extension Location {
    static let localRoot = Location(fileSystem: .local, path: .root)
}

extension EngineClient {
    /// Every status that was reported. For a closed client.
    func statuses() async -> [EngineStatus] {
        var statuses: [EngineStatus] = []
        for await update in updates {
            if case .status(let status) = update { statuses.append(status) }
        }
        return statuses
    }
}
