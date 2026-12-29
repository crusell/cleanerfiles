import Diagnostics
import Foundation
import NIOSSL
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

// Helpers for the suites that transfer data with a session that has logged in.

/// The login as `demo` with the password `secret`, to a server without `FEAT`.
let transferLogin = """
    S: 220 Ready
    C: USER demo
    S: 331 Password
    C: PASS secret
    S: 230 Logged in
    C: FEAT
    S: 502 Unknown command
    C: TYPE I
    S: 200 Binary
    C: SYST
    S: 215 UNIX Type: L8
    C: PWD
    S: 257 "/"

    """

/// Shows that the session is still in step with the server.
let transferPWD = "\nC: PWD\nS: 257 \"/\""

/// The transcript server for a login and then `script`.
func transferServer(_ script: String) throws -> TranscriptServer {
    try TranscriptServer(Transcript(name: "inline", text: transferLogin + script))
}

/// Logs in to a server on 127.0.0.1.
func transferSession(
    port: UInt16, mode: FTPDataMode = .passive, keepsAlive: Bool = true, limits: FTPTimeLimits = FTPTimeLimits(),
    clock: any Clock<Duration> = SuspendingClock()
) async throws -> FTPSession {
    struct UnexpectedTLS: Error {}
    var spec = ConnectionSpec(protocol: .ftp, host: "127.0.0.1")
    spec.port = port
    spec.user = "demo"
    return try await FTPSession.connect(
        to: spec, mode: mode, keepsAliveDuringTransfers: keepsAlive, makeTLSContext: { throw UnexpectedTLS() },
        needCredential: { _ in Secret(bytes: "secret".utf8) }, limits: limits, clock: clock)
}

/// Logs in, runs `body` and plays `script` to its end. Returns what the server received on data connections.
@discardableResult
func playTransfer(
    _ script: String, mode: FTPDataMode = .passive, keepsAlive: Bool = true, limits: FTPTimeLimits = FTPTimeLimits(),
    clock: any Clock<Duration> = SuspendingClock(), _ body: (FTPSession) async throws -> Void
) async throws -> [UInt8] {
    let server = try transferServer(script)
    let session = try await transferSession(
        port: server.port, mode: mode, keepsAlive: keepsAlive, limits: limits, clock: clock)
    do {
        try await body(session)
    } catch {
        Issue.record(error)
    }
    await session.disconnect()
    return try await server.finish()
}

func expectInStep(_ session: FTPSession) async throws {
    #expect(try await session.command(CommandLine("PWD")).code == 257)
}

func readAll(_ source: any ByteSource) async throws -> [UInt8] {
    var bytes: [UInt8] = []
    while let piece = try await source.read(upTo: 256 * 1024) {
        #expect(!piece.isEmpty)
        bytes += piece
    }
    return bytes
}

/// Bytes in which a lost or repeated piece shows.
func transferPattern(_ count: Int) -> [UInt8] {
    // It repeats after 2 MiB. Made once, because a debug build needs seconds for 32 MiB and holds up the other tests.
    let period = (0..<min(count, 1 << 21)).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 13) }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(count)
    while bytes.count < count { bytes += period.prefix(count - bytes.count) }
    return bytes
}

// MARK: - Cancellation

/// Cancels a transfer while no data is on its way. `script` ends with `R: end` and the late reply of the server.
/// `transfer` calls its second argument when everything has been sent, and then waits.
func cancelAtAQuietPoint(
    _ script: String, mode: FTPDataMode = .passive,
    _ transfer: @escaping @Sendable (FTPSession, _ isQuiet: @Sendable () -> Void) async throws -> Void
) async throws {
    let server = try transferServer(script + transferPWD)
    let session = try await transferSession(port: server.port, mode: mode)
    let isQuiet = Flag()
    let task = Task { try await transfer(session) { isQuiet.set() } }
    try await waitUntil { isQuiet.isSet }
    let time = try await ContinuousClock().measure {
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        try await expectInStep(session)
        await session.disconnect()
        try await server.finish()
    }
    #expect(time < .seconds(1))
}

/// Cancels a transfer while data is on its way. The last line of `script` is the `D` or `R` step that is cut off.
/// `transfer` calls its second argument when the data flows, and goes on.
func cancelInFlight(
    _ script: String, mode: FTPDataMode = .passive,
    _ transfer: @escaping @Sendable (FTPSession, _ isFlowing: @Sendable () -> Void) async throws -> Void
) async throws {
    let lastLine = (transferLogin + script).utf8.count { $0 == UInt8(ascii: "\n") } + 1
    let server = try transferServer(script)
    let session = try await transferSession(port: server.port, mode: mode)
    let isFlowing = Flag()
    let task = Task { try await transfer(session) { isFlowing.set() } }
    try await waitUntil { isFlowing.isSet }
    let time = await ContinuousClock().measure {
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        let failure = await #expect(throws: TranscriptFailure.self) { try await server.finish() }
        #expect(failure?.reason == .closedByClient)
        #expect(failure?.line == lastLine)
    }
    #expect(time < .seconds(1))
    await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("PWD")) }
    await session.disconnect()
}

final class Flag: Sendable {
    private let state = Mutex(false)
    var isSet: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}
