import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// The door of the module for `EngineService`.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_Connection {
    @Test(arguments: FTPOptions.Encoding.allCases)
    func onlyUTF8IsAskedFor(_ encoding: FTPOptions.Encoding) async throws {
        var options = FTPOptions()
        options.encoding = encoding
        let asked = encoding == .utf8 ? "C: OPTS UTF8 ON\nS: 200 OK\n" : ""
        let (server, spec) = try server(
            """
            S: 220 Ready
            C: USER demo
            S: 331 Password
            C: PASS secret
            S: 230 Logged in
            C: FEAT
            S: 211-Features
            S:  UTF8
            S: 211 End
            \(asked)C: TYPE I
            S: 200 Binary
            C: SYST
            S: 215 UNIX Type: L8
            C: PWD
            S: 257 "/"
            """, options)
        let connection = try await open(spec)
        await connection.disconnect()
        try await server.finish()
    }

    @Test func anAnonymousLoginAsksForNothing() async throws {
        var options = FTPOptions()
        options.anonymous = true
        var (server, spec) = try server(
            """
            S: 220 Ready
            C: USER anonymous
            S: 331 Your address as password
            C: PASS anonymous
            S: 230 Logged in

            """ + agreement, options)
        spec.user = nil
        let connection = try await FTPConnection.open(spec, verifyCertificate: nil) { _ in
            Issue.record("asked for a credential")
            throw CancellationError()
        }
        #expect(connection.fileSystem.id == .connection(spec.id))
        await connection.disconnect()
        try await server.finish()
    }

    @Test func theTimeZoneAndTheEncodingReachAListing() async throws {
        var options = FTPOptions()
        options.encoding = .latin1
        options.serverTimeZone = "GMT+0100"
        options.listCommand = .list
        let (server, spec) = try server(
            login + """
                C: EPSV
                S: 229 Entering (|||{dataport}|)
                C: CWD /d
                S: 250 OK
                C: LIST
                S: 150 Go
                D: -rw-r--r-- 1 u g 5 Jan  1  2020 é
                D: close
                S: 226 Done
                """, options)
        let connection = try await open(spec)
        let entries = try await connection.fileSystem.entries(path("d"))
        // The two bytes of UTF-8, read as Latin-1.
        #expect(entries.map(\.name.display) == ["Ã©"])
        // 2020-01-01 00:00 at one hour east of Greenwich.
        let expected: Int64 = 1_577_833_200
        #expect(entries.first?.modified?.seconds == expected)
        await connection.disconnect()
        try await server.finish()
    }

    @Test func disconnectForgetsThePassword() async throws {
        let (server, spec) = try server(login, FTPOptions())
        let connection = try await open(spec)
        #expect(await connection.holdsPassword)
        await connection.disconnect()
        #expect(await !connection.holdsPassword)
        try await server.finish()
    }

    @Test func onlyAnAnsweredKeepAliveIsCounted() async throws {
        let clock = ManualClock()
        let (server, spec) = try server(login + "C: NOOP\nS: 200 OK\nC: NOOP\nS: close", FTPOptions())
        let connection = try await open(spec, clock: clock)
        await clock.waitForSleeper()
        #expect(await connection.answeredKeepAlives == 0)
        clock.advance(by: .seconds(30))
        try await waitUntil { await connection.answeredKeepAlives == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .seconds(30))
        // The server has read the second one and hung up.
        try await server.finish()
        // This waits until the keep-alive has given the session back.
        await #expect(throws: VFSError.connectionLost) {
            _ = try await connection.fileSystem.stat(.root, followSymlinks: false)
        }
        #expect(await connection.answeredKeepAlives == 1)
        await connection.disconnect()
    }

    @Test func optionsOfAnotherProtocolAreRefused() async {
        var spec = ConnectionSpec(protocol: .ftp, host: "127.0.0.1")
        spec.options = .webdav(WebDAVOptions())
        await #expect(throws: VFSError.nameInvalid("options")) { _ = try await open(spec) }
    }

    // MARK: - Helpers

    private func server(_ script: String, _ options: FTPOptions) throws -> (TranscriptServer, ConnectionSpec) {
        let server = try TranscriptServer(Transcript(name: "inline", text: script))
        var spec = spec(port: server.port)
        spec.options = .ftp(options)
        return (server, spec)
    }

    private func open(
        _ spec: ConnectionSpec, clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> FTPConnection {
        try await FTPConnection.open(
            spec, verifyCertificate: nil, needCredential: { _ in Secret(bytes: "secret".utf8) }, clock: clock)
    }
}
