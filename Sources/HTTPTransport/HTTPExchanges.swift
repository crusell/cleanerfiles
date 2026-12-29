import Diagnostics
import Foundation
import Synchronization
import VFS

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The delegate of the session: hands each event to the exchange it belongs to, and asks the hooks.
final class HTTPExchanges: NSObject, URLSessionDataDelegate {
    private let answerChallenge: HTTPTransport.ChallengeHook?
    private let checkServer: HTTPTransport.ServerTrustHook?
    /// By task. nil after `end`.
    private let running = Mutex<[Int: HTTPExchange]?>([:])

    init(answerChallenge: HTTPTransport.ChallengeHook?, checkServer: HTTPTransport.ServerTrustHook?) {
        self.answerChallenge = answerChallenge
        self.checkServer = checkServer
    }

    /// nil if the transport was invalidated: a session that has ended may not make a task, on Linux it stops the process.
    func add(_ exchange: HTTPExchange, _ makeTask: () -> URLSessionDataTask) -> URLSessionDataTask? {
        running.withLock { running in
            guard running != nil else { return nil }
            let task = makeTask()
            running?[task.taskIdentifier] = exchange
            return task
        }
    }

    #if !canImport(Darwin)
        /// FoundationNetworking waits for a challenge to each request, which a streamed body does not survive. So the
        /// last answer goes out with the later requests, by origin. On macOS URLSession does that.
        private let authorizations = Mutex<[HTTPExchange.Origin: String]>([:])

        func authorization(for url: URL) -> String? {
            authorizations.withLock { $0[HTTPExchange.Origin(url)] }
        }
    #endif

    func end() {
        let exchanges = running.withLock { running in
            defer { running = nil }
            return running
        }
        for exchange in (exchanges ?? [:]).values { exchange.end(.connectionLost) }
    }

    private func exchange(_ task: URLSessionTask) -> HTTPExchange? {
        running.withLock { $0?[task.taskIdentifier] }
    }

    // MARK: - Data

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let response = response as? HTTPURLResponse {
            exchange(dataTask)?.receive(response, mayBeChallenged: answerChallenge != nil)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        exchange(dataTask)?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        running.withLock { $0?.removeValue(forKey: task.taskIdentifier) }?.complete(error)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        exchange(task)?.noteActivity()
    }

    /// The stream was already given to the task, and what it has sent cannot be read again.
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        exchange(task)?.end(.connectionLost)
        completionHandler(nil)
    }

    // MARK: - Redirects

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(exchange(task)?.mayFollow(newRequest) == true ? newRequest : nil)
    }

    // MARK: - Challenges

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        #if canImport(Darwin)
            if space.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                return checkServer(space, for: exchange(task), completionHandler)
            }
        #endif
        guard let exchange = exchange(task), !space.isProxy(),
            let method = HTTPChallenge.Method(space.authenticationMethod)
        else { return completionHandler(.performDefaultHandling, nil) }
        let response = challenge.failureResponse as? HTTPURLResponse
        let leave: @Sendable () -> Void = {
            #if canImport(Darwin)
                // URLSession would send the request once more, and it cannot repeat a streamed body.
                if let response {
                    exchange.leaveUnanswered(response)
                    return completionHandler(.cancelAuthenticationChallenge, nil)
                }
            #endif
            completionHandler(.performDefaultHandling, nil)
        }
        guard let answerChallenge, exchange.isFor(space) else { return leave() }
        let question = HTTPChallenge(
            method: method, realm: space.realm, previousFailures: challenge.previousFailureCount)
        exchange.ask {
            switch try await answerChallenge(question) {
            case .credential(let user, let password):
                // URLCredential takes no other form (security.md section 5.5).
                let password = password.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
                #if !canImport(Darwin)
                    let value = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
                    self.authorizations.withLock { $0[exchange.origin] = value }
                #endif
                completionHandler(
                    .useCredential, URLCredential(user: user, password: password, persistence: .forSession))
            case .otherMethod:
                #if canImport(Darwin)
                    completionHandler(.rejectProtectionSpace, nil)
                #else
                    // There is no other, and this would cancel the request.
                    leave()
                #endif
            case .none: leave()
            }
        } orElse: {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    #if canImport(Darwin)
        /// On a connection that several requests share, the first of them asks.
        private func checkServer(
            _ space: URLProtectionSpace, for exchange: HTTPExchange?,
            _ completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            guard let checkServer else { return completionHandler(.performDefaultHandling, nil) }
            guard let trust = space.serverTrust, let exchange, !space.isProxy() else {
                return completionHandler(.cancelAuthenticationChallenge, nil)
            }
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []
            let identity = HTTPServerIdentity(
                host: space.host, port: space.port, certificates: chain.map { SecCertificateCopyData($0) as Data })
            let credential = URLCredential(trust: trust)
            exchange.ask {
                try await checkServer(identity)
                completionHandler(.useCredential, credential)
            } orElse: {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    #endif
}

extension HTTPChallenge.Method {
    fileprivate init?(_ method: String) {
        switch method {
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodDefault: self = .basic
        case NSURLAuthenticationMethodHTTPDigest: self = .digest
        case NSURLAuthenticationMethodNTLM: self = .ntlm
        case NSURLAuthenticationMethodNegotiate: self = .negotiate
        default: return nil
        }
    }
}
