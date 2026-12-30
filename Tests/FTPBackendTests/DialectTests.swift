import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let folder = path("pub")
private let notes = path("pub/notes.txt")
private let new = path("pub/new.txt")

/// A whole session with each kind of server that no container provides, or not in this form. Each transcript also proves
/// that the client sends nothing else.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_Dialects {
    @Test func withoutFEAT() async throws { try await session("without-feat", resumesDownloads: false) }
    @Test func withoutMLSD() async throws { try await session("without-mlsd") }
    @Test func withoutSIZE() async throws { try await session("without-size") }
    @Test func withoutREST() async throws { try await session("without-rest", resumesDownloads: false) }
    @Test func iisInMSDOSStyle() async throws { try await session("iis-msdos", isWindows: true) }
    @Test func iisInUNIXStyle() async throws { try await session("iis-unix", isWindows: true) }
    @Test func pureFTPd() async throws { try await session("pure-ftpd") }
    @Test func anUnroutablePassiveAddress() async throws { try await session("pasv-unroutable") }
    @Test func activeModeWithEPRT() async throws { try await session("active-eprt", mode: .active) }
    @Test func activeModeWithPORT() async throws { try await session("active-port", mode: .active) }

    @Test func aServerThatClosesDuringADownload() async throws {
        try await play("closing-421") { files in
            await expect(.connectionLost) { _ = try await files.readAll(notes) }
            await expect(.connectionLost) { _ = try await files.stat(notes, followSymlinks: true) }
        }
    }

    @Test func aServerThatWantsAnAccount() async throws {
        let server = try TranscriptServer(Transcript(fixture: "ftp/account-332.transcript"))
        await expect(.authenticationFailed(reason: "account required")) {
            _ = try await transferSession(port: server.port)
        }
        try await server.finish()
    }

    private func session(
        _ name: String, resumesDownloads: Bool = true, isWindows: Bool = false, mode: FTPDataMode = .passive
    ) async throws {
        let received = try await play(name, mode: mode) { files in
            let capabilities = files.capabilities(at: folder)
            #expect(capabilities.resumeRead == resumesDownloads)
            #expect(capabilities.caseSensitive == !isWindows)

            let entries = try await files.entries(folder)
            #expect(entries.map(\.name.display) == ["notes.txt", "reports"])
            #expect(entries.map(\.kind) == [.file, .directory])
            #expect(entries.first?.size == 7)
            #expect(entries.map(\.modified?.seconds) == [1_577_836_800, 1_577_836_800])

            #expect(try await files.readAll(notes) == Data("hello\r\n".utf8))
            if resumesDownloads {
                #expect(try await readAll(files.openRead(notes, offset: 2)) == Array("llo\r\n".utf8))
            } else {
                await expect(.unsupported(operation: "resume")) { _ = try await files.openRead(notes, offset: 2) }
            }

            try await files.writeFile(new, Data("hello".utf8))
            try await files.writeFile(new, Data("!!".utf8), options: WriteOptions(mode: .resume(at: 5)))
            try await files.remove(new)
        }
        #expect(received == Array("hello!!".utf8))
    }

    @discardableResult
    private func play(
        _ name: String, mode: FTPDataMode = .passive, _ body: (FTPFileSystem) async throws -> Void
    ) async throws -> [UInt8] {
        let server = try TranscriptServer(Transcript(fixture: "ftp/\(name).transcript"))
        let files = FTPFileSystem(
            id: .connection(UUID()), session: try await transferSession(port: server.port, mode: mode))
        do { try await body(files) } catch { Issue.record(error) }
        await files.disconnect()
        return try await server.finish()
    }
}
