import Diagnostics
import EngineProtocol
import Foundation
import Synchronization
import VFS

private let log = Log(.engineClient)

/// How the engine is, as far as the app can see.
public enum EngineStatus: Sendable, Equatable {
    /// There is no session. The next request makes one, which launches the engine.
    case idle
    case starting
    /// `hello` has had no answer for 1 s: "Waiting for the background service". It is not an error yet.
    case waiting
    case running(HelloReply)
    /// The engine has gone, with every connection and every request it had. The next request relaunches it.
    case interrupted
    /// The same, but it was the third crash within 60 s, so every request fails until `allowRelaunch`.
    case stopped
}

public enum EngineUpdate: Sendable, Equatable {
    case status(EngineStatus)
    /// Never `listingBatch`, `measureTreeProgress`, `syncCompareProgress` or `requestCancelled`, which the client keeps.
    case event(EngineEvent)
}

/// The app's side of the engine. It lives as long as the app does and replaces its session when the engine has gone, so
/// whoever holds it, such as a `RemoteFileSystem`, survives a relaunch.
public final class EngineClient: Sendable {
    typealias MakeSession =
        @Sendable (
            _ onEvent: @escaping @Sendable (EngineEvent) -> Void, _ onInterruption: @escaping @Sendable () -> Void
        ) throws -> ClientSession

    /// `hello` without an answer. launchd can hold the launch of the engine for up to 10 s, so the limit is longer.
    private static let waitingAfter = Duration.seconds(1)
    private static let timeout = Duration.seconds(15)

    private struct State {
        var hello: Hello
        var session: ClientSession?
        /// Of the current session, if there is one. What an older one still reports is ignored.
        var number = 0
        var helloTimer: Task<Void, Never>?
        var status = EngineStatus.idle
        var policy = RelaunchPolicy()
        var isClosed = false
    }

    /// The changes of the status and the events, in order, for one reader. Nothing is dropped, so somebody has to read
    /// them for as long as the client lives.
    public let updates: AsyncStream<EngineUpdate>
    /// Used only under the lock, which keeps the order.
    private let sink: AsyncStream<EngineUpdate>.Continuation
    private let state: Mutex<State>
    private let clock: any Clock<Duration>
    private let time: @Sendable () -> Duration
    private let makeSession: MakeSession

    /// Launches nothing: the first request does. `hello` opens every session. `handler` answers the engine.
    public convenience init(hello: Hello, handler: any EngineRequestHandler) {
        self.init(hello: hello, clock: ContinuousClock()) { onEvent, onInterruption in
            try ClientSession(handler: handler, onEvent: onEvent, onInterruption: onInterruption) {
                try EngineConnection(onEvent: $0, onRequest: $1, onInterruption: $2)
            }
        }
    }

    init<C: Clock<Duration>>(hello: Hello, clock: C, makeSession: @escaping MakeSession) {
        state = Mutex(State(hello: hello))
        self.clock = clock
        let start = clock.now
        time = { start.duration(to: clock.now) }
        self.makeSession = makeSession
        (updates, sink) = AsyncStream.makeStream()
    }

    /// Does not close the session: a stream of `list`, `measureTree` or `syncCompare` can still hold it.
    deinit {
        state.withLock { $0.helloTimer }?.cancel()
        sink.finish()
    }

    public var status: EngineStatus { state.withLock { $0.status } }

    // MARK: Requests

    /// Makes a session if there is none. A `.failure` reply is thrown as its `VFSError`. Cancelling the task ends the
    /// wait at once and sends `cancelRequest`; the engine may have carried out the request already. For `list`,
    /// `measureTree` and `syncCompare` use `list(_:)`, `measureTree(_:)` and `syncCompare(_:)`: what comes before the
    /// reply would be lost here. Never send `hello`: the client does.
    ///
    /// `id` is for a request that runs as a job with that id, whose events can come before the reply.
    public func send(_ request: Request, id: RequestID = RequestID()) async throws -> Reply {
        if case .updateSettings(let settings) = request { state.withLock { $0.hello.settings = settings } }
        return try await currentSession().send(request, id: id)
    }

    /// Asks at once, not when the stream is first read. The stream keeps the session, and ending it early cancels the
    /// listing in the engine.
    public func list(_ directory: Location) -> AsyncThrowingStream<[Entry], any Error> {
        do {
            return try currentSession().list(directory)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    /// The user's Try Again after `stopped`.
    public func allowRelaunch() {
        state.withLock { state in
            guard state.status == .stopped else { return }
            state.policy = RelaunchPolicy()
            change(&state, to: .idle)  // not `interrupted`, which reports a crash
        }
    }

    /// Ends the session, but not the client: the next request makes a new one, whose `hello` opens a queue again that
    /// has halted. Running requests fail with `cancelled`. This is not a crash, so the status becomes `idle`. Does
    /// nothing without a session, so also after `close` and while `stopped`.
    public func renewSession() {
        let session = state.withLock { state in
            state.session == nil ? nil : end(&state, as: .idle)
        }
        session?.close()
    }

    /// Ends the client. Running requests fail with `cancelled`, later ones with `connectionLost`. More than one call is
    /// fine.
    public func close() {
        let session = state.withLock { state in
            state.isClosed = true
            defer { sink.finish() }
            return end(&state, as: .idle)
        }
        session?.close()
    }

    // MARK: Sessions

    func currentSession() throws(VFSError) -> ClientSession {
        let result: Result<ClientSession, VFSError> = state.withLock { state in
            if let session = state.session { return .success(session) }
            guard !state.isClosed, state.status != .stopped else { return .failure(.connectionLost) }
            let number = state.number + 1
            let session: ClientSession
            do {
                session = try makeSession(
                    { [weak self] in self?.received($0, in: number) }, { [weak self] in self?.interrupted(number) })
            } catch {
                log.error("Cannot reach the engine: \(.public(String(reflecting: error)))")
                return .failure(
                    .other(domain: "EngineClient", code: 0, message: "The background service cannot be started."))
            }
            state.number = number
            state.session = session
            change(&state, to: .starting)
            session.hello(state.hello) { [weak self] in self?.answered($0, in: number) }
            state.helloTimer = Task { [weak self, clock] in
                do {
                    try await clock.sleep(for: Self.waitingAfter)
                    self?.isLate(number)
                    try await clock.sleep(for: Self.timeout - Self.waitingAfter)
                    self?.end(number, failingWith: .timedOut)
                } catch {}  // answered in time, or the session is over
            }
            return .success(session)
        }
        return try result.get()
    }

    private func received(_ event: EngineEvent, in number: Int) {
        state.withLock { state in
            guard number == state.number else { return }
            sink.yield(.event(event))
        }
    }

    private func answered(_ result: Result<HelloReply, VFSError>, in number: Int) {
        switch result {
        case .success(let reply):
            state.withLock { state in
                guard number == state.number else { return }
                state.helloTimer?.cancel()
                change(&state, to: .running(reply))
            }
        case .failure(let error):
            end(number, failingWith: error)
        }
    }

    private func isLate(_ number: Int) {
        state.withLock { state in
            guard number == state.number, state.status == .starting else { return }
            change(&state, to: .waiting)
        }
    }

    /// A session without a good answer to `hello` is of no use. Its requests wait for that answer too.
    private func end(_ number: Int, failingWith error: VFSError) {
        let session: ClientSession? = state.withLock { state in
            guard number == state.number else { return nil }
            if case .running = state.status { return nil }
            return end(&state, as: .idle)
        }
        guard let session else { return }
        log.error("The engine did not answer hello: \(.public(String(reflecting: error)))")
        session.close(failingWith: error)
    }

    private func interrupted(_ number: Int) {
        // Released outside the lock.
        _ = state.withLock { state -> ClientSession? in
            guard number == state.number else { return nil }
            let allowsRelaunch = state.policy.allowsRelaunch(afterCrashAt: time())
            if !allowsRelaunch { log.error("The engine crashed three times within 60 s and is not relaunched") }
            return end(&state, as: allowsRelaunch ? .interrupted : .stopped)
        }
    }

    private func end(_ state: inout State, as status: EngineStatus) -> ClientSession? {
        state.helloTimer?.cancel()
        state.helloTimer = nil
        state.number += 1
        change(&state, to: status)
        return state.session.take()
    }

    private func change(_ state: inout State, to status: EngineStatus) {
        guard status != state.status else { return }
        state.status = status
        sink.yield(.status(status))
    }
}
