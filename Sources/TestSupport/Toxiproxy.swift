import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A toxic of toxiproxy (`testing.md` section 8.1): a fault on one direction of one proxy.
public struct Toxic: Sendable, Equatable {
    public enum Direction: String, Sendable { case upstream, downstream }

    /// toxiproxy's name, e.g. `limit_data`.
    public let type: String
    public let direction: Direction
    public let attributes: [String: Double]

    public var name: String { "\(type)_\(direction.rawValue)" }

    public static func latency(
        _ delay: Duration, jitter: Duration = .zero, _ direction: Direction = .downstream
    ) -> Toxic {
        Toxic(
            type: "latency", direction: direction,
            attributes: ["latency": milliseconds(delay), "jitter": milliseconds(jitter)])
    }

    public static func bandwidth(kilobytesPerSecond rate: Int, _ direction: Direction = .downstream) -> Toxic {
        Toxic(type: "bandwidth", direction: direction, attributes: ["rate": Double(rate)])
    }

    public static func slowClose(_ delay: Duration, _ direction: Direction = .downstream) -> Toxic {
        Toxic(type: "slow_close", direction: direction, attributes: ["delay": milliseconds(delay)])
    }

    /// With `.zero` the data stops and the connection stays open until the toxic is removed.
    public static func timeout(_ limit: Duration, _ direction: Direction = .downstream) -> Toxic {
        Toxic(type: "timeout", direction: direction, attributes: ["timeout": milliseconds(limit)])
    }

    public static func resetPeer(after delay: Duration = .zero, _ direction: Direction = .downstream) -> Toxic {
        Toxic(type: "reset_peer", direction: direction, attributes: ["timeout": milliseconds(delay)])
    }

    public static func slicer(
        averageSize: Int, sizeVariation: Int = 0, delay: Duration = .zero, _ direction: Direction = .downstream
    ) -> Toxic {
        Toxic(
            type: "slicer", direction: direction,
            attributes: [
                "average_size": Double(averageSize), "size_variation": Double(sizeVariation),
                // Microseconds, unlike the other delays.
                "delay": (delay / .microseconds(1)).rounded(.down),
            ])
    }

    public static func limitData(bytes: Int, _ direction: Direction = .downstream) -> Toxic {
        Toxic(type: "limit_data", direction: direction, attributes: ["bytes": Double(bytes)])
    }

    /// Drops portions of the data; `rate` is the share from 0 to 1. toxiproxy works above TCP, so nothing sends them
    /// again: the stream goes on without them.
    public static func packetLoss(
        rate: Double, correlation: Double = 0, _ direction: Direction = .downstream
    ) -> Toxic {
        Toxic(
            type: "packet_loss", direction: direction, attributes: ["loss_rate": rate, "correlation": correlation])
    }

    /// Whole milliseconds.
    private static func milliseconds(_ duration: Duration) -> Double { (duration / .milliseconds(1)).rounded(.down) }
}

/// A client of the HTTP API of toxiproxy.
public struct Toxiproxy: Sendable {
    public struct ProxyState: Sendable, Equatable {
        public let isEnabled: Bool
        /// The names of its toxics.
        public let toxics: [String]

        public init(isEnabled: Bool, toxics: [String]) {
            self.isEnabled = isEnabled
            self.toxics = toxics
        }
    }

    private let endpoint: URL

    public init(endpoint: URL) {
        self.endpoint = endpoint
    }

    /// From `CFM_TEST_TOXIPROXY`; nil when no server runs.
    public static var current: Toxiproxy? {
        TestEndpoints.current.value(for: "CFM_TEST_TOXIPROXY").flatMap { URL(string: $0) }.map(Toxiproxy.init)
    }

    public func add(_ toxic: Toxic, to proxy: String) async throws {
        struct Body: Encodable {
            let name, type, stream: String
            let toxicity: Int
            let attributes: [String: Double]
        }
        let body = Body(
            name: toxic.name, type: toxic.type, stream: toxic.direction.rawValue, toxicity: 1,
            attributes: toxic.attributes)
        try await send("POST", "/proxies/\(proxy)/toxics", body: try JSONEncoder().encode(body))
    }

    public func remove(_ toxic: Toxic, from proxy: String) async throws {
        try await send("DELETE", "/proxies/\(proxy)/toxics/\(toxic.name)")
    }

    /// Every proxy by its name.
    public func proxies() async throws -> [String: ProxyState] {
        struct Listed: Decodable {
            struct Toxic: Decodable {
                let name: String
            }
            let enabled: Bool
            let toxics: [Toxic]
        }
        return try JSONDecoder().decode([String: Listed].self, from: try await state())
            .mapValues { ProxyState(isEnabled: $0.enabled, toxics: $0.toxics.map(\.name)) }
    }

    /// Where each proxy connects to, as `host:port`, by the name of the proxy.
    public func upstreams() async throws -> [String: String] {
        struct Listed: Decodable {
            let upstream: String
        }
        return try JSONDecoder().decode([String: Listed].self, from: try await state()).mapValues(\.upstream)
    }

    /// Off is what `testing.md` calls `down`: no new connection, and the open ones are closed.
    public func setEnabled(_ enabled: Bool, proxy: String) async throws {
        try await send("POST", "/proxies/\(proxy)", body: try JSONEncoder().encode(["enabled": enabled]))
    }

    /// Where the proxy connects to, as `host:port`. toxiproxy closes the open connections of the proxy.
    /// `reset` does not take this back.
    public func setUpstream(_ upstream: String, proxy: String) async throws {
        try await send("POST", "/proxies/\(proxy)", body: try JSONEncoder().encode(["upstream": upstream]))
    }

    /// Runs `body` with `upstream` and sets `original` afterwards, also after an error or a cancellation. The caller
    /// gives `original`, because a run that crashed may have left another one on the server.
    public func withUpstream(
        _ upstream: String, restoring original: String, of proxy: String, _ body: () async throws -> Void
    ) async throws {
        try await withCleanup {
            try await setUpstream(upstream, proxy: proxy)
            try await body()
        } cleanup: {
            try await setUpstream(original, proxy: proxy)
        }
    }

    /// The JSON that toxiproxy answers about all its proxies.
    public func state() async throws -> Data {
        try await send("GET", "/proxies")
    }

    /// Enables every proxy and removes every toxic.
    public func reset() async throws {
        try await send("POST", "/reset")
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.connectionProxyDictionary = [:]  // the server is on this machine
        return URLSession(configuration: configuration)
    }()

    private struct Refused: Error, CustomStringConvertible {
        let method: String
        let path: String
        let status: Int

        var description: String { "toxiproxy: \(method) \(path) gave status \(status)" }
    }

    @discardableResult
    private func send(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: endpoint.appending(path: path))
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await Self.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard 200..<300 ~= status else { throw Refused(method: method, path: path, status: status) }
        return data
    }
}
