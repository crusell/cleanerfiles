import Diagnostics
import Foundation
import HTTPTransport
import Synchronization
import TestSupport
import VFS

/// A server that plays `script`, and the address of its root.
struct HTTPScript {
    let server: HTTPTranscriptServer
    let base: String

    init(_ script: String) throws {
        server = try HTTPTranscriptServer(
            Transcript(name: "inline", text: script, isHTTP: true))
        base = "http://127.0.0.1:\(server.port)"
    }

    func url(_ path: String) -> URL { URL(string: base + path, encodingInvalidCharacters: false)! }
}

/// Plays `script` to `body`. Reports what the server has seen before what the client made of it.
@discardableResult
func play<T: Sendable>(
    _ script: String, with transport: HTTPTransport = HTTPTransport(),
    _ body: (HTTPTransport, HTTPScript) async throws -> T
) async throws -> T {
    let script = try HTTPScript(script)
    let result: Result<T, any Error>
    do { result = .success(try await body(transport, script)) } catch { result = .failure(error) }
    try await script.server.finish()
    transport.invalidate()
    return try result.get()
}

extension HTTPResponse {
    /// Reads the body to its end.
    func data() async throws -> Data {
        var data = Data()
        while let part = try await body.read(upTo: 64 << 10) { data += part }
        return data
    }

    func text() async throws -> String { String(decoding: try await data(), as: UTF8.self) }
}

/// Makes `length` zero bytes on demand and counts them.
final class CountingSource: ByteSource {
    private let length: Int
    private let state = Mutex((read: 0, closes: 0))

    init(length: Int) { self.length = length }

    var count: Int { state.withLock { $0.read } }
    var closes: Int { state.withLock { $0.closes } }

    func read(upTo count: Int) async throws -> Data? {
        state.withLock { state in
            let next = min(count, length - state.read)
            state.read += next
            return next == 0 ? nil : Data(count: next)
        }
    }

    func close() async { state.withLock { $0.closes += 1 } }
}

/// Waits until `value` has not changed for a while.
func settled(_ value: () -> Int) async throws -> Int {
    var last = value()
    var quiet = 0
    while quiet < 5 {
        try await Task.sleep(for: .milliseconds(100))
        let now = value()
        quiet = now == last && now > 0 ? quiet + 1 : 0
        last = now
    }
    return last
}

/// What the kernel holds of the connections to `port`, sent but not yet read. On Linux its buffers grow to some MiB,
/// so there a test of the client has to leave them out. Elsewhere 0: they are small enough to count.
func heldByKernel(port: UInt16) throws -> Int {
    #if os(Linux)
        // To the end, because the file says that it is empty.
        let file = try FileHandle(forReadingFrom: URL(filePath: "/proc/net/tcp"))
        let table = String(decoding: try file.readToEnd() ?? Data(), as: UTF8.self)
        return table.split(separator: "\n").dropFirst().reduce(0) { sum, line in
            let fields = line.split(separator: " ")
            let ports = fields[1...2].map { UInt16($0.split(separator: ":")[1], radix: 16) }
            guard ports.contains(port) else { return sum }
            return sum + fields[4].split(separator: ":").reduce(0) { $0 + (Int($1, radix: 16) ?? 0) }
        }
    #else
        return 0
    #endif
}

/// Waits until `condition` holds, for at most 5 s.
func eventually(_ condition: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
}

func secret(_ text: String) -> Secret { Secret(bytes: Array(text.utf8)) }
