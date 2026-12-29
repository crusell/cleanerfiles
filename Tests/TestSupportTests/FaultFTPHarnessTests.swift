import Foundation
import TestSupport
import Testing

/// The FTP proxies of `testing.md` section 8.1: the control port and each passive port of a server have one proxy each,
/// so a fault on one leaves the others alone. Seen from a small client of plain FTP.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Harness {
    private static let proxy = "vsftpd-tls12"
    private static let passivePorts: ClosedRange<UInt16> = 21100...21103
    private static let slowPort: UInt16 = 21100
    private static let otherPort: UInt16 = 21101
    /// In kilobytes per second. The listing of `seed/many` is a few hundred kilobytes, so this makes it take some
    /// seconds.
    private static let rate = 80
    private static let entries = 5_000
    /// vsftpd picks one of the four ports at random, so this many misses in a row do not happen.
    private static let passiveAttempts = 64
    /// Of everything that must happen.
    private static let limit: Duration = .seconds(10)

    // MARK: - The client

    /// The reply that was not the one expected. It never holds the command, which may be the password.
    private struct Unexpected: Error, CustomStringConvertible {
        let expected: Int
        let reply: String

        var description: String { "expected reply \(expected), got: \(reply)" }
    }

    private struct NoSuchPassivePort: Error, CustomStringConvertible {
        let port: UInt16

        var description: String { "EPSV did not name port \(port) in \(Fault_FTP_Harness.passiveAttempts) attempts" }
    }

    private struct Control: Sendable {
        let socket: LoopbackSocket

        /// The last line of the next reply, which must have `code`.
        @discardableResult
        func reply(_ code: Int) async throws -> String {
            let line = try await onDedicatedThread {
                func next() throws -> String {
                    String(decoding: try socket.readLine(deadline: .now + limit), as: UTF8.self)
                        .trimmingCharacters(in: .newlines)
                }
                var line = try next()
                // A reply of several lines starts with `code-` and ends with `code `.
                if line.dropFirst(3).hasPrefix("-") {
                    let end = "\(line.prefix(3)) "
                    repeat { line = try next() } while !line.hasPrefix(end)
                }
                return line
            }
            guard line.hasPrefix("\(code) ") else { throw Unexpected(expected: code, reply: line) }
            return line
        }

        func send(_ command: String) async throws {
            try await onDedicatedThread {
                try socket.write(Array("\(command)\r\n".utf8), deadline: .now + limit)
            }
        }

        @discardableResult
        func command(_ command: String, _ code: Int) async throws -> String {
            try await send(command)
            return try await reply(code)
        }
    }

    private func connect(port: UInt16) async throws -> LoopbackSocket {
        try await onDedicatedThread { try .connect(port: port, deadline: .now + Self.limit) }
    }

    private func logIn() async throws -> Control {
        let endpoint = try #require(TestEndpoints.ftpMain)
        let port = try #require(endpoint.split(separator: ":").last.flatMap { UInt16($0) })
        let user = try #require(TestEndpoints.user)
        let password = try #require(TestEndpoints.password)
        let control = Control(socket: try await connect(port: port))
        try await control.reply(220)
        try await control.command("USER \(user)", 331)
        try await control.command("PASS \(password)", 230)
        try await control.command("TYPE I", 200)
        return control
    }

    /// A data connection to `port`. Each `EPSV` gives up the port of the one before.
    private func openData(_ control: Control, port: UInt16) async throws -> LoopbackSocket {
        for _ in 0..<Self.passiveAttempts {
            // 229 Entering Extended Passive Mode (|||21100|).
            let fields = try await control.command("EPSV", 229).split(separator: "|")
            if fields.count == 3, UInt16(fields[1]) == port { return try await connect(port: port) }
        }
        throw NoSuchPassivePort(port: port)
    }

    /// What is left on the data connection, and when it ended.
    private func readToEnd(_ data: LoopbackSocket) async throws -> (bytes: [UInt8], ended: ContinuousClock.Instant) {
        try await onDedicatedThread {
            var received: [UInt8] = []
            while case let bytes = try data.read(deadline: .now + Self.limit), !bytes.isEmpty { received += bytes }
            return (received, .now)
        }
    }

    /// The lines of files; every entry of `seed/many` is one.
    private func fileLines(_ listing: [UInt8]) -> Int {
        listing.split(separator: UInt8(ascii: "\n")).count { $0.first == UInt8(ascii: "-") }
    }

    private func toxiproxy() throws -> Toxiproxy { try #require(Toxiproxy.current) }

    private func slowDownTheSlowPort() async throws {
        try await toxiproxy().add(
            .bandwidth(kilobytesPerSecond: Self.rate), to: "\(Self.proxy)-\(Self.slowPort)")
    }

    // MARK: - The proxies

    @Test func aSlowPassivePortLeavesTheControlConnectionFast() async throws {
        // Both are logged in before the listing, so that neither connect nor login is measured.
        let first = try await logIn()
        let second = try await logIn()
        try await slowDownTheSlowPort()
        let data = try await openData(first, port: Self.slowPort)

        let start = ContinuousClock.now
        try await first.command("LIST seed/many", 150)
        let opened = ContinuousClock.now
        var listing = try await onDedicatedThread { try data.read(deadline: .now + Self.limit) }
        try #require(!listing.isEmpty)

        async let rest = readToEnd(data)
        let asked = ContinuousClock.now
        try await second.command("NOOP", 200)
        let answered = ContinuousClock.now
        let (bytes, ended) = try await rest
        listing += bytes

        #expect(opened - start < .seconds(1))
        #expect(opened < ended)
        #expect(answered - asked < .seconds(1))
        #expect(answered < ended, "the listing was over before NOOP was answered")
        #expect(listing.count / Self.rate >= 3_000, "too short a listing for this rate")
        // Half of what the rate gives, because toxiproxy sends the bytes in portions.
        #expect(ended - start >= .milliseconds(listing.count / Self.rate / 2))
        #expect(fileLines(listing) == Self.entries)
        try await first.reply(226)
    }

    @Test func anotherPassivePortIsNotSlowed() async throws {
        let control = try await logIn()
        try await slowDownTheSlowPort()
        let data = try await openData(control, port: Self.otherPort)

        let start = ContinuousClock.now
        try await control.command("LIST seed/many", 150)
        let (listing, ended) = try await readToEnd(data)

        // The slowed port needs at least 3 s.
        #expect(ended - start < .seconds(2))
        #expect(fileLines(listing) == Self.entries)
        try await control.reply(226)
    }

    @Test func eachPassivePortHasAProxyOfItsOwn() async throws {
        struct Listed: Decodable {
            let enabled: Bool
            let upstream: String
        }
        let proxies = try JSONDecoder().decode([String: Listed].self, from: try await toxiproxy().state())
        for port in Self.passivePorts {
            let proxy = try #require(proxies["\(Self.proxy)-\(port)"], "no proxy for port \(port)")
            #expect(proxy.enabled, "port \(port)")
            #expect(proxy.upstream == "\(Self.proxy):\(port)")
        }
    }
}
