import Foundation
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// The WebDAV part of the suite of `testing.md` section 5. That of the transport is in `HTTPTransportTests`.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_HTTP_Errors {
    private static let f = path("f")

    /// The engine tries again after its own wait: `VFSError` cannot carry that of the server.
    @Test func aBusyServerIsRetryable() async throws {
        try await play("webdav-busy") { files async throws in
            let error = await #expect(throws: VFSError.serverBusy) { _ = try await stat(files) }
            #expect(error?.isRetryable == true)
            #expect(try await stat(files).size == 5)
        }
    }

    @Test func aRedirectToAnotherHostIsNotFollowed() async throws {
        try await play("webdav-elsewhere") { files async throws in
            await #expect(
                throws: VFSError.other(
                    domain: "webdav", code: 308, message: "The server redirects to another address")
            ) { _ = try await stat(files) }
        }
    }

    @Test func aFullServerIsNotRetryable() async throws {
        try await play("webdav-full") { files async throws in
            let error = await #expect(throws: VFSError.insufficientSpace) {
                try await files.writeFile(
                    Self.f, Data("hello".utf8), options: WriteOptions(mode: .create, expectedSize: 5))
            }
            #expect(error?.isRetryable == false)
        }
    }

    @Test func aTruncatedBodyIsReadOnFromItsEnd() async throws {
        try await play("webdav-truncated") { files async throws in
            let source = try await files.openRead(Self.f, offset: 0)
            var received = 0
            await #expect(throws: VFSError.connectionLost) {
                while let data = try await source.read(upTo: 100) { received += data.count }
            }
            #expect(received == 4)
            let rest = try await files.openRead(Self.f, offset: 4)
            while let data = try await rest.read(upTo: 100) { received += data.count }
            #expect(received == 10)
        }
    }

    @Test func aServerWithoutADAVHeaderIsNoWebDAV() async throws {
        let server = try HTTPTranscriptServer(fixture: "http/webdav-no-dav-header.transcript")
        await #expect(throws: VFSError.unsupported(operation: "PROPFIND")) {
            _ = try await WebDAVFileSystem.connect(configuration(port: server.port), id: .local) { _ in
                Issue.record("asked for a password")
                return secret("password")
            }
        }
        try await server.finish()
    }

    private func stat(_ files: WebDAVFileSystem) async throws -> Entry {
        try await files.stat(Self.f, followSymlinks: true)
    }

    private func play(_ name: String, _ body: (WebDAVFileSystem) async throws -> Void) async throws {
        let server = try HTTPTranscriptServer(fixture: "http/\(name).transcript")
        let client = try WebDAVClient(configuration(port: server.port)) { secret("password") }
        let files = WebDAVFileSystem(
            id: .local, client: client, profile: .generic, hasFreeSpace: true, refusesBackslash: false,
            uploadName: { "new" }, uploadPause: .milliseconds(1))
        do { try await body(files) } catch { Issue.record(error) }
        files.disconnect()
        try await server.finish()
    }
}
