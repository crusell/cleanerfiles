import Foundation
import TestSupport
import Testing

/// The tools of the fault tier (`testing.md` section 8.1) against the compose stack, seen from a plain TCP connection:
/// sshd sends its identification line at once, and a key exchange packet of about 1 KB after that of the client.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SSH_Harness {
    private static let proxy = "sshd-main"
    private static let service = "sshd-main"
    /// Of everything that must happen.
    private static let limit: Duration = .seconds(10)
    /// Of a wait for something that must not happen.
    private static let silence: Duration = .milliseconds(500)

    private struct Failure: Error, Equatable {}

    // MARK: - The connection

    private func toxiproxy() throws -> Toxiproxy { try #require(Toxiproxy.current) }

    private func connect() async throws -> LoopbackSocket {
        let endpoint = try #require(TestEndpoints.sshMain)
        let port = try #require(endpoint.split(separator: ":").last.flatMap { UInt16($0) })
        return try await onDedicatedThread { try .connect(port: port, deadline: .now + Self.limit) }
    }

    private func read(_ socket: LoopbackSocket, within limit: Duration = limit) async throws -> [UInt8] {
        try await onDedicatedThread { try socket.read(deadline: .now + limit) }
    }

    /// The bytes that `read` returns, none at an orderly end, or nil when the peer has reset the connection. That may
    /// show already while connecting.
    private func bytesOrReset(_ read: () async throws -> [UInt8]) async throws -> [UInt8]? {
        do {
            return try await read()
        } catch LoopbackSocket.Failure.reset {
            return nil
        }
    }

    private func readLine(_ socket: LoopbackSocket) async throws -> String {
        try await onDedicatedThread {
            String(decoding: try socket.readLine(deadline: .now + Self.limit), as: UTF8.self)
        }
    }

    private func write(_ text: String, to socket: LoopbackSocket) async throws {
        try await onDedicatedThread { try socket.write(Array(text.utf8), deadline: .now + Self.limit) }
    }

    private func expectBanner(
        on socket: LoopbackSocket, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        #expect(try await readLine(socket).hasPrefix("SSH-2.0-"), sourceLocation: sourceLocation)
    }

    private func expectCleanConnection(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await expectBanner(on: connect(), sourceLocation: sourceLocation)
    }

    /// The connection stays open and gives no byte.
    private func expectSilence(
        on socket: LoopbackSocket, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        await #expect(throws: LoopbackSocket.Failure.timedOut, sourceLocation: sourceLocation) {
            try await read(socket, within: Self.silence)
        }
    }

    /// Runs `body` with `toxic` on the proxy, removes it and expects a clean connection again.
    private func with(_ toxic: Toxic, _ body: () async throws -> Void) async throws {
        let toxiproxy = try toxiproxy()
        try await toxiproxy.add(toxic, to: Self.proxy)
        #expect(try await toxiproxy.proxies()[Self.proxy]?.toxics == [toxic.name])
        try await body()
        try await toxiproxy.remove(toxic, from: Self.proxy)
        #expect(try await toxiproxy.proxies()[Self.proxy]?.toxics == [])
        try await expectCleanConnection()
    }

    // MARK: - Each toxic

    @Test func latencyDelaysTheBanner() async throws {
        let delay: Duration = .seconds(1)
        try await with(.latency(delay)) {
            let start = ContinuousClock.now
            try await expectCleanConnection()
            #expect(ContinuousClock.now - start >= delay)
        }
    }

    @Test func aDisabledProxyGivesNoByte() async throws {
        let toxiproxy = try toxiproxy()
        try await toxiproxy.setEnabled(false, proxy: Self.proxy)
        // The port forwarding of the container runtime may accept the connection before it finds nobody behind it.
        do {
            #expect(try await bytesOrReset { try await read(connect()) } ?? [] == [])
        } catch LoopbackSocket.Failure.system(ECONNREFUSED) {
        }
        try await toxiproxy.setEnabled(true, proxy: Self.proxy)
        try await expectCleanConnection()
    }

    @Test func bandwidthSlowsTheKeyExchangePacket() async throws {
        try await with(.bandwidth(kilobytesPerSecond: 1)) {
            let socket = try await connect()
            try await expectBanner(on: socket)
            let start = ContinuousClock.now
            try await write("SSH-2.0-Harness\r\n", to: socket)
            // The packet starts with its length, without these four bytes (RFC 4253 section 6).
            var packet: [UInt8] = []
            while packet.count < 4 || packet.count < 4 + packet[..<4].reduce(0, { $0 << 8 | Int($1) }) {
                let bytes = try await read(socket)
                try #require(!bytes.isEmpty)
                packet += bytes
            }
            #expect(packet.count > 500)
            // Half of what the rate gives, because toxiproxy sends the bytes in portions.
            #expect(ContinuousClock.now - start >= .milliseconds(packet.count / 2))
        }
    }

    @Test func slowCloseDelaysTheEnd() async throws {
        let delay: Duration = .seconds(1)
        try await with(.slowClose(delay)) {
            let socket = try await connect()
            try await expectBanner(on: socket)
            let start = ContinuousClock.now
            // sshd says what is wrong and closes.
            try await write("not an identification\r\n", to: socket)
            while let bytes = try await bytesOrReset({ try await read(socket) }), !bytes.isEmpty {}
            #expect(ContinuousClock.now - start >= delay)
        }
    }

    @Test func timeoutZeroStopsTheData() async throws {
        try await with(.timeout(.zero)) {
            try await expectSilence(on: connect())
        }
    }

    @Test func resetPeerEndsTheConnectionWithoutAByte() async throws {
        try await with(.resetPeer()) {
            let bytes = try await bytesOrReset { try await read(connect()) }
            #expect(bytes ?? [] == [])
            // Which one it is depends on the port forwarding of the container runtime.
            print("Fault_SSH_Harness: reset_peer gave", bytes == nil ? "a reset" : "an orderly end")
        }
    }

    @Test func slicerCutsTheBannerIntoPieces() async throws {
        try await with(.slicer(averageSize: 4, delay: .milliseconds(100))) {
            let socket = try await connect()
            var pieces: [[UInt8]] = []
            while pieces.last?.last != UInt8(ascii: "\n") {
                let piece = try await read(socket)
                try #require(!piece.isEmpty)
                pieces.append(piece)
            }
            #expect(pieces.count > 1)
            #expect(String(decoding: pieces.joined(), as: UTF8.self).hasPrefix("SSH-2.0-"))
        }
    }

    @Test func limitDataEndsAfterTheBytes() async throws {
        try await with(.limitData(bytes: 5)) {
            let socket = try await connect()
            var received: [UInt8] = []
            while case let bytes = try await read(socket), !bytes.isEmpty { received += bytes }
            #expect(String(decoding: received, as: UTF8.self) == "SSH-2")
        }
    }

    @Test func fullPacketLossStopsTheData() async throws {
        try await with(.packetLoss(rate: 1)) {
            try await expectSilence(on: connect())
        }
    }

    // MARK: - The compose stack

    @Test func aPausedServiceIsSilentUntilItGoesOn() async throws {
        let stack = try ComposeStack()
        try await stack.pause(Self.service)
        let socket = try await connect()
        try await expectSilence(on: socket)
        try await stack.unpause(Self.service)
        try await expectBanner(on: socket)
    }

    @Test func execReturnsTheOutputOfRoot() async throws {
        #expect(try await ComposeStack().exec(Self.service, ["id", "-u"]) == "0\n")
    }

    @Test func aRestartedServiceAnswersAgain() async throws {
        let before = try await connect()
        try await expectBanner(on: before)
        try await ComposeStack().restart(Self.service)
        // The old connection has ended, so this was a restart.
        #expect(try await bytesOrReset { try await read(before) } ?? [] == [])
        try await withDeadline(Self.limit) {
            while true {
                do {
                    return try await expectCleanConnection()
                } catch is LoopbackSocket.Failure {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
    }

    /// With the real clean-ups and an overlap state of its own, because the trait of the suite holds the shared one.
    @Test(arguments: [false, true])
    func theScopingTraitLeavesNothingBehind(throwing: Bool) async throws {
        let toxiproxy = try toxiproxy()
        let trait = FaultResetTrait(overlap: FaultResetTrait.Overlap())
        let test = try #require(Test.current)
        let scope: @Sendable () async throws -> Void = {
            try await trait.provideScope(for: test, testCase: nil) {
                let toxic = Toxic.latency(.seconds(1))
                try await toxiproxy.add(toxic, to: Self.proxy)
                try await toxiproxy.setEnabled(false, proxy: Self.proxy)
                try await ComposeStack().pause(Self.service)
                #expect(
                    try await toxiproxy.proxies()[Self.proxy] == .init(isEnabled: false, toxics: [toxic.name]))
                if throwing { throw Failure() }
            }
        }
        if throwing {
            await #expect(throws: Failure()) { try await scope() }
        } else {
            try await scope()
        }
        #expect(try await toxiproxy.proxies()[Self.proxy] == .init(isEnabled: true, toxics: []))
        try await expectCleanConnection()
    }

    @Test func removeFaultsRemovesNetem() async throws {
        let stack = try ComposeStack()
        do {
            try await stack.dropPackets()
        } catch  where "\(error)".contains("qdisc kind is unknown") || "\(error)".contains("No such file or directory")
        {
            try Test.cancel("the kernel of the container runtime has no sch_netem: \(error)")
        }
        try await expectSilence(on: connect())
        try await stack.removeFaults()
        #expect(try await !stack.exec(Self.service, ["tc", "qdisc", "show", "dev", "eth0"]).contains("netem"))
        try await expectCleanConnection()
    }

    @Test func theLogHoldsTheLastLinesOfSshd() async throws {
        let socket = try await connect()
        try await expectBanner(on: socket)
        // sshd says that this is no identification, on its standard error.
        try await write("not an identification\r\n", to: socket)
        while let bytes = try await bytesOrReset({ try await read(socket) }), !bytes.isEmpty {}
        let stack = try ComposeStack()
        let log = try await stack.logs(Self.service)
        #expect(log.contains("banner exchange"), "\(log)")
        #expect(log.split(whereSeparator: \.isNewline).count <= 200)
        #expect(try await stack.logs(Self.service, lines: 3).split(whereSeparator: \.isNewline).count == 3)
    }

    /// The upstream of each proxy by its name.
    private func upstreams() async throws -> [String: String] {
        struct Listed: Decodable {
            let upstream: String
        }
        return try JSONDecoder().decode([String: Listed].self, from: try await toxiproxy().state()).mapValues(
            \.upstream)
    }

    @Test func theUpstreamOfSshSwapIsSwitchedAndRestored() async throws {
        let endpoint = try #require(TestEndpoints.sshSwap)
        let port = try #require(endpoint.split(separator: ":").last.flatMap { UInt16($0) })
        try await toxiproxy().withUpstream("sshd-altkey:22", restoring: "sshd-main:22", of: "ssh-swap") {
            #expect(try await upstreams()["ssh-swap"] == "sshd-altkey:22")
            try await expectBanner(
                on: onDedicatedThread { try .connect(port: port, deadline: .now + Self.limit) })
        }
        #expect(try await upstreams()["ssh-swap"] == "sshd-main:22")
    }

    // MARK: - The end

    /// Last in the source, and so in the run: no test above has left a toxic, a disabled proxy or another upstream.
    @Test func everyProxyIsLeftAsConfigured() async throws {
        struct Configured: Decodable {
            let name: String
            let upstream: String
        }
        let file = URL(filePath: #filePath)  // <root>/Tests/TestSupportTests/FaultHarnessTests.swift
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Servers/toxiproxy.json")
        let configured = try JSONDecoder().decode([Configured].self, from: Data(contentsOf: file))
        try #require(!configured.isEmpty)
        let proxies = try await toxiproxy().proxies()
        let upstreams = try await upstreams()
        for proxy in configured {
            #expect(proxies[proxy.name] == .init(isEnabled: true, toxics: []), "\(proxy.name)")
            #expect(upstreams[proxy.name] == proxy.upstream, "\(proxy.name)")
        }
    }
}
