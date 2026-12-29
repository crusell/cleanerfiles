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
        case waitingForSource, sending, waitingForReply, asking, receiving
    }

    private struct State {
        var task: URLSessionTask?
        var phase: Phase
        var hook: Task<Void, Never>?
        var watchdog: Task<Void, Never>?
        var lastActivity = SuspendingClock.now

        var caller: CheckedContinuation<HTTPResponse, any Error>?
        var response: HTTPURLResponse?
        /// Set at the end. nil inside means that the body is complete.
        var result: VFSError??

        var chunks: [Data] = []
        var unread = 0
        var received: UInt64 = 0
        var reader: CheckedContinuation<Void, Never>?
    }

    private let request: HTTPRequest
    private let dataStall: Duration
    private let upload: HTTPUpload?
    private let state: Mutex<State>
    /// One signal for each time that the reader has made room, or the exchange has ended.
    private let room = DispatchSemaphore(value: 0)

    /// The callback of the session waits while the reader has this much before it.
    private static let mostUnread = 256 << 10

    init(request: HTTPRequest, dataStall: Duration) {
        self.request = request
        self.dataStall = dataStall
        if case .stream(let source, let length) = request.body {
            upload = HTTPUpload(source: source, length: length)
        } else {
            upload = nil
        }
        state = Mutex(State(phase: upload == nil ? .waitingForReply : .sending))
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
    func end(_ error: VFSError?) {
        let (task, caller, reader, hook, isFirst) = state.withLock { state in
            let isFirst = state.result == nil
            if isFirst { state.result = .some(error) }
            defer {
                state.caller = nil
                state.reader = nil
                state.hook = nil
            }
            if isFirst {
                state.chunks = []
                state.unread = 0
            }
            state.watchdog?.cancel()
            return (state.task, state.caller, state.reader, state.hook, isFirst)
        }
        guard isFirst else { return }
        hook?.cancel()
        upload?.end()
        if let task { onSessionCalls { task.cancel() } }
        caller?.resume(throwing: error ?? .connectionLost)
        reader?.resume()
        room.signal()
    }

    // MARK: - Rules of the delegate

    /// Whether a redirect stays at the origin and can be repeated as it was.
    func mayFollow(_ redirected: URLRequest) -> Bool {
        guard request.followsRedirects, upload == nil, redirected.httpMethod == request.method, let url = redirected.url
        else { return false }
        return Origin(url) == origin
    }

    /// No redirect leaves the origin, so nobody else should ask.
    func isFor(_ space: URLProtectionSpace) -> Bool {
        return space.host.lowercased() == origin.host && space.port == origin.port
    }

    var origin: Origin { Origin(request.url) }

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
    func ask(_ hook: @escaping @Sendable () async throws -> Void, orElse refuse: @escaping @Sendable () -> Void) {
        let hasEnded = state.withLock { state in
            guard state.result == nil else { return true }
            let phase = state.phase
            state.phase = .asking
            state.hook = Task { [self] in
                do {
                    try await hook()
                    self.state.withLock { state in
                        if state.phase == .asking { state.phase = phase }
                        state.lastActivity = .now
                    }
                } catch {
                    end(vfsError(error, host: ""))
                    refuse()
                }
            }
            return false
        }
        if hasEnded { refuse() }
    }

    // MARK: - Events

    /// More of the body has gone out.
    func noteActivity() { state.withLock { $0.lastActivity = .now } }

    private func note(_ progress: HTTPUpload.Progress) {
        state.withLock { state in
            guard state.phase == .waitingForSource || state.phase == .sending else { return }
            state.lastActivity = .now
            switch progress {
            case .waitingForSource: state.phase = .waitingForSource
            case .sending: state.phase = .sending
            case .sent: state.phase = .waitingForReply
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
                state.received = 0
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
            returning: HTTPResponse(status: response.statusCode, headers: headers, body: HTTPBody(exchange: self)))
    }

    func receive(_ data: Data) {
        let reader = state.withLock { state in
            state.lastActivity = .now
            guard state.result == nil else { return nil as CheckedContinuation<Void, Never>? }
            state.received += UInt64(data.count)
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

    func complete(_ error: (any Error)?) {
        if let error { return finish(vfsError(error, host: request.url.host() ?? "")) }
        let (held, isCut) = state.withLock { state in
            (state.caller == nil ? nil : state.response, Self.isCut(state, method: request.method))
        }
        // A 401 that no credential has changed.
        if let held { deliver(held) }
        finish(isCut ? .connectionLost : nil)
    }

    /// URLSession does not report every body that ends too early. The length of a decoded body says nothing.
    private static func isCut(_ state: State, method: String) -> Bool {
        guard let response = state.response, method != "HEAD", ![204, 304].contains(response.statusCode),
            response.value(forHTTPHeaderField: "Content-Encoding") == nil,
            let length = response.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init)
        else { return false }
        return state.received < length
    }

    /// Gives a `401` to the caller, as an answer without a body.
    func leaveUnanswered(_ response: HTTPURLResponse) {
        deliver(response)
        finish(nil)
    }

    /// The end that the server has made. What has arrived can still be read.
    private func finish(_ error: VFSError?) {
        let (caller, reader, hook) = state.withLock { state in
            defer {
                state.caller = nil
                state.reader = nil
                state.hook = nil
            }
            if state.result == nil { state.result = .some(error) }
            state.watchdog?.cancel()
            return (state.caller, state.reader, state.hook)
        }
        hook?.cancel()
        upload?.end()
        caller?.resume(throwing: error ?? .connectionLost)
        reader?.resume()
        room.signal()
    }

    // MARK: - Reading

    func read(upTo count: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            while true {
                let next = try state.withLock { state -> Data?? in
                    if let first = state.chunks.first {
                        let part = first.prefix(count)
                        if part.count == first.count {
                            state.chunks.removeFirst()
                        } else {
                            state.chunks[0] = first.dropFirst(count)
                        }
                        state.unread -= part.count
                        return .some(part)
                    }
                    guard let result = state.result else { return nil }
                    if let error = result { throw error }
                    return .some(nil)
                }
                if let next {
                    room.signal()
                    return next
                }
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
            end(.cancelled)
        }
    }

    // MARK: - Time limits

    /// Ends the exchange if nothing has happened for too long. Returns how long to wait before looking again, or nil
    /// when the exchange has ended.
    private func timeLeft() -> Duration? {
        let left = state.withLock { state -> Duration? in
            guard state.result == nil else { return nil }
            let shortest = min(dataStall, request.replyTimeout)
            let limit: Duration
            switch state.phase {
            case .asking, .waitingForSource: return shortest
            // A reader or a source that takes its time is not the fault of the server.
            case .receiving where state.reader == nil: return shortest
            case .sending, .receiving: limit = dataStall
            case .waitingForReply: limit = request.replyTimeout
            }
            // Another phase can begin at any moment, with a shorter limit.
            return min(limit - state.lastActivity.duration(to: .now), shortest)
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

    deinit { exchange.end(nil) }

    func read(upTo count: Int) async throws -> Data? { try await exchange.read(upTo: count) }
    func close() async { exchange.end(nil) }
}
