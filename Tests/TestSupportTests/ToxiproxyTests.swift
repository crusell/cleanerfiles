import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Toxiproxy {
    private struct Request: Sendable {
        let method: String
        let path: String
        let body: String
    }

    private struct Failure: Error, Equatable {}

    /// Makes one call against an HTTP stub that answers it with `status` and `answer`, and returns the request.
    private func record(
        status: Int = 200, answer: String = "{}", _ call: (Toxiproxy) async throws -> Void
    ) async throws -> Request {
        try #require(try await record(1, status: status, answer: answer, call).first)
    }

    /// As above, for a call that makes `count` requests.
    private func record(
        _ count: Int, status: Int = 200, answer: String = "{}", _ call: (Toxiproxy) async throws -> Void
    ) async throws -> [Request] {
        let listener = try LoopbackSocket.listen()
        async let requests = onDedicatedThread {
            try (0..<count).map { _ in try Self.serve(listener, status: status, answer: answer) }
        }
        let endpoint = try #require(URL(string: "http://127.0.0.1:\(listener.port)"))
        try await call(Toxiproxy(endpoint: endpoint))
        return try await requests
    }

    private static func serve(_ listener: LoopbackSocket, status: Int, answer: String) throws -> Request {
        let deadline = ContinuousClock.now + .seconds(10)
        let connection = try listener.accept(deadline: deadline)
        defer { connection.close() }
        func line() throws -> String {
            String(decoding: try connection.readLine(deadline: deadline), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let start = try line().split(separator: " ").map(String.init)
        var length = 0
        while case let header = try line(), !header.isEmpty {
            let pair = header.split(separator: ":", maxSplits: 1)
            if pair.first?.lowercased() == "content-length" {
                length = Int(pair.last?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0
            }
        }
        var body: [UInt8] = []
        while body.count < length {
            let bytes = try connection.read(deadline: deadline)
            if bytes.isEmpty { break }
            body += bytes
        }
        let reply = "HTTP/1.1 \(status) Stub\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n"
        try connection.write(Array((reply + answer).utf8), deadline: deadline)
        return Request(method: start[0], path: start[1], body: String(decoding: body, as: UTF8.self))
    }

    /// The same JSON with its keys in order.
    private func canonical(_ json: String) throws -> String {
        let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: .sortedKeys), as: UTF8.self)
    }

    private static let toxics: [(toxic: Toxic, type: String, stream: String, attributes: String)] = [
        (
            .latency(.milliseconds(300), jitter: .milliseconds(100)), "latency", "downstream",
            #"{"latency":300,"jitter":100}"#
        ),
        (.latency(.seconds(2), .upstream), "latency", "upstream", #"{"latency":2000,"jitter":0}"#),
        (.bandwidth(kilobytesPerSecond: 512), "bandwidth", "downstream", #"{"rate":512}"#),
        (.slowClose(.seconds(3), .upstream), "slow_close", "upstream", #"{"delay":3000}"#),
        (.timeout(.zero), "timeout", "downstream", #"{"timeout":0}"#),
        (.timeout(.milliseconds(1500), .upstream), "timeout", "upstream", #"{"timeout":1500}"#),
        (.resetPeer(), "reset_peer", "downstream", #"{"timeout":0}"#),
        (.resetPeer(after: .milliseconds(20), .upstream), "reset_peer", "upstream", #"{"timeout":20}"#),
        (
            .slicer(averageSize: 1), "slicer", "downstream",
            #"{"average_size":1,"size_variation":0,"delay":0}"#
        ),
        (
            .slicer(averageSize: 64, sizeVariation: 8, delay: .milliseconds(2), .upstream), "slicer", "upstream",
            #"{"average_size":64,"size_variation":8,"delay":2000}"#
        ),
        (.limitData(bytes: 262_144, .upstream), "limit_data", "upstream", #"{"bytes":262144}"#),
        (.packetLoss(rate: 1), "packet_loss", "downstream", #"{"loss_rate":1,"correlation":0}"#),
        (
            .packetLoss(rate: 0.25, correlation: 0.5, .upstream), "packet_loss", "upstream",
            #"{"loss_rate":0.25,"correlation":0.5}"#
        ),
    ]

    @Test(arguments: toxics.indices)
    func addSendsTheToxic(index: Int) async throws {
        let (toxic, type, stream, attributes) = Self.toxics[index]
        #expect(toxic.name == "\(type)_\(stream)")
        let request = try await record { try await $0.add(toxic, to: "sshd-main") }
        #expect(request.method == "POST")
        #expect(request.path == "/proxies/sshd-main/toxics")
        let expected = """
            {"name":"\(type)_\(stream)","type":"\(type)","stream":"\(stream)","toxicity":1,"attributes":\(attributes)}
            """
        #expect(try canonical(request.body) == canonical(expected))
        // `canonical` takes 300.0 for 300, but toxiproxy reads most attributes as integers.
        #expect(!request.body.contains(".0"), "\(request.body)")
    }

    @Test func removeDeletesTheToxicByName() async throws {
        let request = try await record(status: 204, answer: "") {
            try await $0.remove(.limitData(bytes: 1), from: "sshd-main")
        }
        #expect(request.method == "DELETE")
        #expect(request.path == "/proxies/sshd-main/toxics/limit_data_downstream")
    }

    @Test func proxiesReturnsTheStateByName() async throws {
        let answer = """
            {"sftpgo":{"name":"sftpgo","listen":"[::]:2209","enabled":false,"toxics":[]},
             "sshd-main":{"name":"sshd-main","enabled":true,"toxics":[{"name":"latency_downstream","type":"latency"}]}}
            """
        let request = try await record(answer: answer) {
            let proxies = try await $0.proxies()
            #expect(
                proxies == [
                    "sftpgo": .init(isEnabled: false, toxics: []),
                    "sshd-main": .init(isEnabled: true, toxics: ["latency_downstream"]),
                ])
        }
        #expect(request.method == "GET")
        #expect(request.path == "/proxies")
    }

    @Test(arguments: [true, false])
    func setEnabledPostsTheFlag(enabled: Bool) async throws {
        let request = try await record { try await $0.setEnabled(enabled, proxy: "ssh-swap") }
        #expect(request.method == "POST")
        #expect(request.path == "/proxies/ssh-swap")
        #expect(try canonical(request.body) == #"{"enabled":\#(enabled)}"#)
    }

    @Test func setUpstreamPostsTheUpstreamAlone() async throws {
        let request = try await record { try await $0.setUpstream("sshd-altkey:22", proxy: "ssh-swap") }
        #expect(request.method == "POST")
        #expect(request.path == "/proxies/ssh-swap")
        #expect(try canonical(request.body) == canonical(#"{"upstream":"sshd-altkey:22"}"#))
    }

    private enum End: CaseIterable { case success, error, cancellation }

    @Test(arguments: End.allCases)
    private func withUpstreamRestoresTheOriginal(end: End) async throws {
        let ran = Recorder<String>()
        let requests = try await record(2) { toxiproxy in
            // A task of its own, so that the cancellation stays in it.
            let task = Task {
                try await toxiproxy.withUpstream("sshd-altkey:22", restoring: "sshd-main:22", of: "ssh-swap") {
                    ran.append("body")
                    switch end {
                    case .success: return
                    case .error: throw Failure()
                    case .cancellation:
                        withUnsafeCurrentTask { $0?.cancel() }
                        try Task.checkCancellation()
                    }
                }
            }
            switch end {
            case .success: try await task.value
            case .error: await #expect(throws: Failure()) { try await task.value }
            case .cancellation: await #expect(throws: CancellationError.self) { try await task.value }
            }
        }
        #expect(ran.values == ["body"])
        #expect(requests.map(\.path) == ["/proxies/ssh-swap", "/proxies/ssh-swap"])
        #expect(
            try requests.map { try canonical($0.body) }
                == ["sshd-altkey:22", "sshd-main:22"].map { try canonical(#"{"upstream":"\#($0)"}"#) })
    }

    @Test func stateReturnsTheAnswerAsItIs() async throws {
        let answer = #"{"ssh-swap":{"upstream":"sshd-main:22","enabled":true}}"#
        let request = try await record(answer: answer) {
            let state = try await $0.state()
            #expect(state == Data(answer.utf8))
        }
        #expect(request.method == "GET")
        #expect(request.path == "/proxies")
    }

    @Test func resetPosts() async throws {
        let request = try await record(status: 204, answer: "") { try await $0.reset() }
        #expect(request.method == "POST")
        #expect(request.path == "/reset")
        #expect(request.body.isEmpty)
    }

    @Test(arguments: [404, 409, 500])
    func anErrorStatusThrowsWithMethodPathAndStatus(status: Int) async throws {
        _ = try await record(status: status, answer: #"{"error":"no"}"#) { toxiproxy in
            let error = await #expect(throws: (any Error).self) {
                try await toxiproxy.add(.timeout(.zero), to: "sshd-main")
            }
            #expect(error.map { "\($0)" } == "toxiproxy: POST /proxies/sshd-main/toxics gave status \(status)")
        }
    }
}
