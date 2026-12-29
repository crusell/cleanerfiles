import Foundation
import Synchronization
import VFS

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// One request and its response. The delegate of the session calls it from any thread.
final class HTTPExchange: Sendable {
    /// What the exchange waits for, which decides how long.
    private enum Phase {
        case waitingForSource, sending, waitingForReply, receiving
    }

    private struct State {
        var task: URLSessionTask?
        var phase: Phase
        /// The questions that are open. Meanwhile the clock stands still.
        var questions = 0
        var hooks: [Task<Void, Never>] = []
        var watchdog: Task<Void, Never>?
        var lastActivity = SuspendingClock.now
        /// Of the body: what the session has got in all, set with the last byte, and what it says it has sent.
        var bodySize: UInt64 = 0
        var bodySent: UInt64 = 0

        var caller: CheckedContinuation<HTTPResponse, any Error>?
        var response: HTTPURLResponse?
        /// Set at the end. nil inside means that the body is complete.
        var result: VFSError??

        var chunks: [Data] = []
        var unread = 0
        var reader: CheckedContinuation<Void, Never>?
    }

    let request: HTTPRequest
    private let upload: HTTPUpload?
    private let trust: HTTPTrustQuestions
    private let made = SuspendingClock.now
    private let state: Mutex<State>
    /// One signal for each time that the reader has made room, or the exchange has ended.
    private let room = DispatchSemaphore(value: 0)

    /// The callback of the session waits while the reader has this much before it.
    private static let mostUnread = 256 << 10

    init(request: HTTPRequest, trust: HTTPTrustQuestions) {
        self.request = request
        self.trust = trust
        if case .stream(let source, let length) = request.body {
            upload = HTTPUpload(source: source, length: length)
        } else {
            upload = nil
        }
        var state = State(phase: upload == nil ? .waitingForReply : .sending)
        if case .data(let data) = request.body { state.bodySize = UInt64(data.count) }
        self.state = Mutex(state)
    }

    // MARK: - Calls of the transport

    /// The body for the request, to be used once.
    func takeStream() -> InputStream? { upload?.stream }

    /// Sends the request and returns when the head of the response is there.
    func start(_ task: URLSessionTask) async throws -> HTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { caller in
                let result = state.withLock { state in
                    if state.result == nil {
                        state.task = task
                        state.caller = caller
                        state.lastActivity = .now
                        state.watchdog = Task { [weak self] in
                            // Holds the exchange only while it looks.
                            while let wait = self?.timeLeft() {
                                do { try await Task.sleep(for: wait, clock: .suspending) } catch { return }
                            }
                        }
                    }
                    return state.result
                }
                if let result {
                    onSessionCalls { task.cancel() }
                    return caller.resume(throwing: result ?? .connectionLost)
                }
                upload?.start(
                    onProgress: { [weak self] in self?.note($0) }, onFailure: { [weak self] in self?.end($0) })
                onSessionCalls { task.resume() }
            }
        } onCancel: {
            end(.cancelled)
        }
    }

    /// Ends the exchange with `error`, or in order if the reader wants no more. The first end counts.
    func end(_ error: VFSError?) { settle(error, isAborted: true) }

    /// Without `isAborted` the server has made the end, and what has arrived can still be read.
    private func settle(_ error: VFSError?, isAborted: Bool) {
        let ended = state.withLock { state -> State? in
            guard state.result == nil else { return nil }
            state.result = .some(error)
            defer {
                state.caller = nil
                state.reader = nil
                state.hooks = []
            }
            if isAborted {
                state.chunks = []
                state.unread = 0
            }
            return state
        }
        guard let ended else { return }
        trust.close(by: self, at: origin)
        ended.watchdog?.cancel()
        for hook in ended.hooks { hook.cancel() }
        upload?.end()
        if isAborted, let task = ended.task { onSessionCalls { task.cancel() } }
        ended.caller?.resume(throwing: error ?? .connectionLost)
        ended.reader?.resume()
        room.signal()
    }

    // MARK: - Rules of the delegate

    /// Whether a redirect stays at the origin and can be repeated as it was.
    func mayFollow(_ redirected: URLRequest) -> Bool {
        guard request.followsRedirects, canRepeat, redirected.httpMethod == request.method, let url = redirected.url
        else { return false }
        return Origin(url) == origin
    }

    /// No redirect leaves the origin, so nobody else should ask.
    func isFor(_ space: URLProtectionSpace) -> Bool {
        return space.host.lowercased() == origin.host && space.port == origin.port
    }

    var origin: Origin { Origin(request.url) }

    /// A source cannot be read again for a second attempt.
    var canRepeat: Bool { upload == nil }

    struct Origin: Hashable {
        let scheme: String?
        let host: String?
        let port: Int

        init(_ url: URL) {
            scheme = url.scheme?.lowercased()
            // Without the brackets of an IPv6 address.
            host = url.host()?.lowercased().trimmingCharacters(in: ["[", "]"])
            port = url.port ?? (scheme == "https" ? 443 : 80)
        }
    }

    /// Runs a hook. The clock stands still meanwhile. If the hook throws, the exchange ends with that error.
    func ask(
        aboutServer: Bool = false, _ hook: @escaping @Sendable () async throws -> Void,
        orElse refuse: @escaping @Sendable () -> Void
    ) {
        let hasEnded = state.withLock { state in
            guard state.result == nil else { return true }
            state.questions += 1
            // Under the lock, so that the end of this request comes after it and closes it.
            if aboutServer { trust.open(by: self, at: origin) }
            state.hooks.append(
                Task { [self] in
                    do {
                        try await hook()
                    } catch {
                        let error = vfsError(error, host: "")
                        // A cancelled question refuses nothing.
                        if aboutServer, error != .cancelled { trust.refuse(error, at: origin) }
                        end(error)
                        refuse()
                    }
                    if aboutServer { trust.close(by: self, at: origin) }
                    self.state.withLock { state in
                        state.questions -= 1
                        state.lastActivity = .now
                    }
                })
            return false
        }
        if hasEnded { refuse() }
    }

    // MARK: - Events

    /// More of the body has gone out, `total` bytes in all.
    func noteSent(_ total: UInt64) {
        state.withLock { state in
            state.bodySent = total
            state.lastActivity = .now
        }
    }

    private func note(_ progress: HTTPUpload.Progress) {
        state.withLock { state in
            guard state.phase == .waitingForSource || state.phase == .sending else { return }
            state.lastActivity = .now
            switch progress {
            case .waitingForSource: state.phase = .waitingForSource
            case .sending: state.phase = .sending
            case .sent(let size):
                state.phase = .waitingForReply
                state.bodySize = size
            }
        }
    }

    func receive(_ response: HTTPURLResponse, mayBeChallenged: Bool) {
        #if !canImport(Darwin)
            // FoundationNetworking also reports interim responses, and a 401 before it asks for a credential.
            guard response.statusCode >= 200 else { return }
            // The body of a 401 that was answered is not part of this response.
            state.withLock { state in
                state.chunks = []
                state.unread = 0
            }
            if response.statusCode == 401, mayBeChallenged {
                return state.withLock { $0.response = response }
            }
        #endif
        deliver(response)
    }

    private func deliver(_ response: HTTPURLResponse) {
        let caller = state.withLock { state in
            defer { state.caller = nil }
            state.response = response
            state.phase = .receiving
            state.lastActivity = .now
            return state.caller
        }
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { headers, field in
            if let name = field.key as? String, let value = field.value as? String { headers[name] = value }
        }
        caller?.resume(
            returning: HTTPResponse(
                status: response.statusCode, url: response.url ?? request.url, headers: headers,
                body: HTTPBody(exchange: self)))
    }

    func receive(_ data: Data) {
        let reader = state.withLock { state in
            state.lastActivity = .now
            guard state.result == nil else { return nil as CheckedContinuation<Void, Never>? }
            state.chunks.append(data)
            state.unread += data.count
            defer { state.reader = nil }
            return state.reader
        }
        reader?.resume()
        #if canImport(Darwin)
            // Holds the server back. `suspend` would not (spike S8).
            while state.withLock({ $0.result == nil && $0.unread >= Self.mostUnread }) { room.wait() }
            state.withLock { $0.lastActivity = .now }
        #endif
    }

    func complete(_ error: (any Error)?, _ response: HTTPURLResponse? = nil) {
        defer { upload?.taskHasCompleted() }
        if let error {
            var error = vfsError(error, host: request.url.host() ?? "")
            // Nobody here has cancelled it, or the exchange would have ended. So another request on the same connection
            // was refused the server's certificate, or the session has gone.
            if error == .cancelled { error = trust.refusal(at: origin, since: made) ?? .connectionLost }
            return settle(error, isAborted: false)
        }
        // A 401 that no credential has changed. Or a redirect without a `Location`, which FoundationNetworking reports in
        // no other way; its body is lost.
        let held = state.withLock { $0.caller == nil ? nil : $0.response ?? response }
        if let held { deliver(held) }
        settle(nil, isAborted: false)
    }

    /// Gives a `401` to the caller, as an answer without a body.
    func leaveUnanswered(_ response: HTTPURLResponse) {
        deliver(response)
        settle(nil, isAborted: false)
    }

    // MARK: - Reading

    /// The reader wants no more. Also when all has arrived, what is unread goes, so `error` tells the end of the body
    /// from its middle.
    func stopReading(_ error: VFSError?) {
        end(error)
        state.withLock { state in
            state.chunks = []
            state.unread = 0
            state.result = .some(error)
        }
    }

    func read(upTo count: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            while true {
                let (next, hasRoom) = try state.withLock { state -> (Data??, Bool) in
                    if let first = state.chunks.first {
                        let part = first.prefix(count)
                        if part.count == first.count {
                            state.chunks.removeFirst()
                        } else {
                            state.chunks[0] = first.dropFirst(count)
                        }
                        let wasFull = state.unread >= Self.mostUnread
                        state.unread -= part.count
                        return (.some(part), wasFull && state.unread < Self.mostUnread)
                    }
                    guard let result = state.result else { return (nil, false) }
                    if let error = result { throw error }
                    return (.some(nil), false)
                }
                if hasRoom { room.signal() }
                if let next { return next }
                await withCheckedContinuation { reader in
                    let mustWait = state.withLock { state in
                        guard state.chunks.isEmpty, state.result == nil else { return false }
                        // Only now can the server be late.
                        state.lastActivity = .now
                        state.reader = reader
                        return true
                    }
                    if !mustWait { reader.resume() }
                }
            }
        } onCancel: {
            stopReading(.cancelled)
        }
    }

    // MARK: - Time limits

    /// Ends the exchange if nothing has happened for too long. Returns how long to wait before looking again, or nil
    /// when the exchange has ended.
    private func timeLeft() -> Duration? {
        let left = state.withLock { state -> Duration? in
            guard state.result == nil else { return nil }
            let shortest = min(request.dataStall, request.replyTimeout)
            guard state.questions == 0, !trust.isOpen(at: origin) else { return shortest }
            let limit: Duration
            switch state.phase {
            case .waitingForSource: return shortest
            // A reader or a source that takes its time is not the fault of the server.
            case .receiving where state.reader == nil: return shortest
            case .sending, .receiving: limit = request.dataStall
            // The session has the whole body, but the server does not. The reports of the session can be late.
            case .waitingForReply where state.bodySent < state.bodySize:
                limit = max(request.dataStall, request.replyTimeout)
            case .waitingForReply: limit = request.replyTimeout
            }
            // Another phase can begin at any moment, with a shorter limit.
            let start = max(state.lastActivity, trust.lastAnswer(at: origin) ?? state.lastActivity)
            return min(limit - start.duration(to: .now), shortest)
        }
        guard let left else { return nil }
        guard left <= .zero else { return left }
        end(.timedOut)
        return nil
    }
}

/// The body of a response. Without a reader the request is cancelled.
private final class HTTPBody: ByteSource {
    private let exchange: HTTPExchange

    init(exchange: HTTPExchange) { self.exchange = exchange }

    deinit { exchange.stopReading(nil) }

    func read(upTo count: Int) async throws -> Data? { try await exchange.read(upTo: count) }
    func close() async { exchange.stopReading(nil) }
}
