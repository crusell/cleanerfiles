import Diagnostics
import Foundation
import VFS

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Requests over one ephemeral `URLSession` for one connection (architecture.md section 3). It keeps no cookies, no
/// cache and no stored credentials. Call `invalidate` in the end.
public final class HTTPTransport: Sendable {
    /// Asked for each challenge of the server. Without one, the caller gets the `401`. On Linux only for Basic.
    public typealias ChallengeHook = @Sendable (HTTPChallenge) async throws -> HTTPChallengeAnswer
    /// Takes the place of the system's evaluation of the server's certificate, so it has to do that itself. Returns
    /// if the server is trusted, else throws the error that the request fails with. Linux has no such hook: the
    /// evaluation of the system stands there.
    public typealias ServerTrustHook = @Sendable (HTTPServerIdentity) async throws -> Void

    private let session: URLSession
    private let exchanges: HTTPExchanges
    private let dataStall: Duration

    public convenience init(
        answerChallenge: ChallengeHook? = nil, checkServer: ServerTrustHook? = nil,
        dataStall: Duration = .seconds(60)
    ) {
        self.init(
            answerChallenge: answerChallenge, checkServer: checkServer, dataStall: dataStall,
            configuration: Self.configuration())
    }

    private init(
        answerChallenge: ChallengeHook?, checkServer: ServerTrustHook?, dataStall: Duration,
        configuration: URLSessionConfiguration
    ) {
        self.dataStall = dataStall
        exchanges = HTTPExchanges(answerChallenge: answerChallenge, checkServer: checkServer)
        let queue = OperationQueue()
        #if canImport(Darwin)
            // A reader that is slow blocks the callback of its own task, so the others need room. The callbacks of one
            // task still come one after the other.
            queue.maxConcurrentOperationCount = 64
        #else
            // Here only the queue keeps them in order, and none of them blocks.
            queue.maxConcurrentOperationCount = 1
        #endif
        session = URLSession(configuration: configuration, delegate: exchanges, delegateQueue: queue)
    }

    deinit { onSessionCalls { [session] in session.invalidateAndCancel() } }

    /// Cancels every request. A request after that fails with `connectionLost`.
    public func invalidate() {
        onSessionCalls { [session, exchanges] in
            exchanges.end()
            session.invalidateAndCancel()
        }
    }

    /// Returns when the head of the response is there, whatever its status. Throws only `VFSError`.
    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        #if !canImport(Darwin)
            if request.isDownload { return try await RangedDownload.start(request) { try await self.exchange($0) } }
        #endif
        return try await exchange(request)
    }

    private func exchange(_ request: HTTPRequest) async throws -> HTTPResponse {
        let exchange = HTTPExchange(request: request, dataStall: dataStall)
        do {
            let message = try urlRequest(request, body: exchange.takeStream())
            let made = await withCheckedContinuation { made in
                onSessionCalls { [session, exchanges] in
                    made.resume(returning: exchanges.add(exchange) { session.dataTask(with: message) })
                }
            }
            guard let task = made else { throw VFSError.connectionLost }
            return try await exchange.start(task)
        } catch {
            exchange.end(vfsError(error, host: request.url.host() ?? ""))
            throw vfsError(error, host: request.url.host() ?? "")
        }
    }

    private static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 8
        // HTTPExchange has the limits. This one would also run while the reader is slow.
        configuration.timeoutIntervalForRequest = 7 * 24 * 3600
        #if canImport(Darwin)
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        return configuration
    }

    private func urlRequest(_ request: HTTPRequest, body: InputStream?) throws -> URLRequest {
        var result = URLRequest(url: request.url)
        #if !canImport(Darwin)
            // Of the caller's headers, one of the same name wins.
            if let value = exchanges.authorization(for: request.url) {
                result.setValue(value, forHTTPHeaderField: "Authorization")
            }
        #endif
        result.timeoutInterval = 7 * 24 * 3600
        result.httpMethod = request.method
        for (name, value) in request.headers {
            // The value can be a secret, so it is not in the error.
            guard !(name + value).unicodeScalars.contains(where: { "\r\n\0".unicodeScalars.contains($0) }) else {
                throw VFSError.unsupported(operation: "HTTP header with a line break")
            }
            result.setValue(value, forHTTPHeaderField: name)
        }
        switch request.body {
        case nil: break
        case .data(let data): result.httpBody = data
        case .stream(_, let length):
            result.httpBodyStream = body
            if let length {
                result.setValue(String(length), forHTTPHeaderField: "Content-Length")
                #if !canImport(Darwin)
                    // Or FoundationNetworking sends the body in chunks all the same.
                    result.setValue(" ", forHTTPHeaderField: "Transfer-Encoding")
                #endif
            }
        }
        return result
    }
}

#if canImport(Darwin)
    func onSessionCalls(_ call: () -> Void) { call() }
#else
    private let sessionCalls = DispatchQueue(label: "HTTPTransport.sessionCalls")

    /// Runs a call of a session or a task, in order. In FoundationNetworking they wait for the queue that all sessions
    /// share, which can itself wait for the source of an upload. If they waited on the threads of the tasks, no thread
    /// would be left for the source.
    func onSessionCalls(_ call: @escaping @Sendable () -> Void) { sessionCalls.async(execute: call) }
#endif
