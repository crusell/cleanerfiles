import Diagnostics
import Foundation
import NIOSSL
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

// Helpers for the suites that transfer data with a session that has logged in.

/// The end of every login to a server without `FEAT`.
let agreement = """
    C: FEAT
    S: 502 Unknown command
    C: TYPE I
    S: 200 Binary
    C: SYST
    S: 215 UNIX Type: L8
    C: PWD
    S: 257 "/"

    """
/// The login as `demo` with the password `secret`.
let login = """
    S: 220 Ready
    C: USER demo
    S: 331 Password
    C: PASS secret
    S: 230 Logged in

    """ + agreement

/// Shows that the session is still in step with the server.
let transferPWD = "\nC: PWD\nS: 257 \"/\""

/// The transcript server for a login and then `script`.
func transferServer(_ script: String) throws -> TranscriptServer {
    try TranscriptServer(Transcript(name: "inline", text: login + script))
}

/// Logs in as `demo`.
func transferSession(
    host: String = "127.0.0.1", port: UInt16, mode: FTPDataMode = .passive, keepsAlive: Bool = true,
    limits: FTPTimeLimits = FTPTimeLimits(), clock: any Clock<Duration> = SuspendingClock(), asksForUTF8: Bool = true
) async throws -> FTPSession {
    var spec = spec(port: port)
    spec.host = host
    return try await FTPSession.connect(
        to: spec, mode: mode, keepsAliveDuringTransfers: keepsAlive, asksForUTF8: asksForUTF8,
        makeTLSConfiguration: noTLS,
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

/// Connects a file system, runs `body` and plays the transcript to its end. Returns what the server received on data
/// connections.
@discardableResult
func playFiles(
    _ transcript: Transcript, mode: FTPDataMode = .passive, options: FTPOptions = FTPOptions(),
    temporaryName: @escaping @Sendable () -> String = { ".aside" }, _ body: (FTPFileSystem) async throws -> Void
) async throws -> [UInt8] {
    let server = try TranscriptServer(transcript)
    let files = FTPFileSystem(
        id: .connection(UUID()),
        session: try await transferSession(port: server.port, mode: mode, asksForUTF8: options.encoding == .utf8),
        options: options,
        temporaryName: temporaryName)
    do { try await body(files) } catch { Issue.record(error) }
    await files.disconnect()
    return try await server.finish()
}

/// For a text without "." and "..".
func path(_ text: String) -> VFSPath {
    try! VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
}

func expectInStep(_ session: FTPSession) async throws {
    #expect(try await session.command(CommandLine("PWD")).code == 257)
}

func expect(
    _ error: VFSError, _ location: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
) async {
    await #expect(throws: error, sourceLocation: location) { try await body() }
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
    Array(SeededContent(seed: 1).bytes(at: 0, count: count))
}

// MARK: - Cancellation

/// `opening` is what the client and the server say before the command, also in the three below.
func cancelAWaitingDownload(_ opening: String, mode: FTPDataMode) async throws {
    let script = opening + "C: RETR a\nS: 150 Opening\nD: hello\nR: end\nS: 426 Aborted"
    try await cancelAtAQuietPoint(script, mode: mode) { session, isQuiet in
        let source = try await session.download("RETR", Array("a".utf8))
        #expect(try await source.read(upTo: 100)?.count == 7)
        isQuiet()
        _ = try await source.read(upTo: 100)
    }
}

func cancelAWaitingUpload(_ opening: String, mode: FTPDataMode, inFinish: Bool) async throws {
    let script = opening + "C: STOR a\nS: 150 Go on\nR: 5\nR: end\nS: 426 Aborted"
    try await cancelAtAQuietPoint(script, mode: mode) { session, isQuiet in
        let sink = try await session.upload("STOR", Array("a".utf8))
        try await sink.write(Data("hello".utf8))
        isQuiet()
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        if inFinish { try await sink.finish() } else { try await sink.write(Data("hello".utf8)) }
    }
}

func cancelADownloadInFlight(_ opening: String, mode: FTPDataMode) async throws {
    let script = opening + "C: RETR a\nS: 150 Opening\nD: " + String(repeating: "x", count: 32 << 20)
    try await cancelInFlight(script, mode: mode) { session, isFlowing in
        let source = try await session.download("RETR", Array("a".utf8))
        var count = 0
        while count < 1 << 20 { count += try await source.read(upTo: 256 * 1024)?.count ?? 0 }
        isFlowing()
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        while try await source.read(upTo: 256 * 1024) != nil {}
    }
}

func cancelAnUploadInFlight(_ opening: String, mode: FTPDataMode) async throws {
    let script = opening + "C: STOR a\nS: 150 Go on\nR[delay=1]: 1073741824"
    try await cancelInFlight(script, mode: mode) { session, isFlowing in
        let sink = try await session.upload("STOR", Array("a".utf8))
        let piece = Data(count: 1 << 20)
        for number in 1... {
            try await sink.write(piece)
            if number == 3 { isFlowing() }
        }
    }
}

/// Cancels a transfer while no data is on its way. `script` ends with `R: end` and the late reply of the server.
/// `transfer` calls its second argument when everything has been sent, and then waits.
private func cancelAtAQuietPoint(
    _ script: String, mode: FTPDataMode,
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
private func cancelInFlight(
    _ script: String, mode: FTPDataMode,
    _ transfer: @escaping @Sendable (FTPSession, _ isFlowing: @Sendable () -> Void) async throws -> Void
) async throws {
    let lastLine = (login + script).utf8.count { $0 == UInt8(ascii: "\n") } + 1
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
