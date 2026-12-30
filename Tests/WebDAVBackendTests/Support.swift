import Diagnostics
import Foundation
import TestSupport
import VFS

@testable import WebDAVBackend

/// One request and its answer in an HTTP transcript.
struct Exchange {
    let text: String

    init(_ request: String, _ answer: String) { self.init(request, [], answer) }

    init(_ request: String, _ headers: [String], body: String? = nil, _ answer: String) {
        text =
            "C: \(request) HTTP/1.1\nC: Accept-Encoding: identity\n" + headers.map { "C: \($0)\n" }.joined() + "C:\n"
            + (body.map { "C: \($0)\n" } ?? "") + answer
    }
}

/// An answer without a body.
func status(_ status: Int, _ headers: String...) -> String {
    "S: HTTP/1.1 \(status) Any\n" + headers.map { "S: \($0)\n" }.joined()
        + (status == 204 ? "" : "S: Content-Length: 0\n") + "S:\n"
}

func multistatus(_ responses: String...) -> String {
    "S: HTTP/1.1 207 Multi-Status\nS: Content-Type: application/xml\nS: Content-Length: {length}\nS:\n"
        + "S: <D:multistatus xmlns:D=\"DAV:\">\(responses.joined())</D:multistatus>\n"
}

func file(_ href: String, size: Int = 1) -> String {
    found(href, "<D:resourcetype/><D:getcontentlength>\(size)</D:getcontentlength>")
}

func folder(_ href: String, _ more: String = "") -> String {
    found(href, "<D:resourcetype><D:collection/></D:resourcetype>\(more)")
}

private func found(_ href: String, _ properties: String) -> String {
    "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>\(properties)</D:prop>"
        + "<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
}

/// A response that has a status and no properties.
func failed(_ href: String, _ status: String) -> String {
    "<D:response><D:href>\(href)</D:href><D:status>HTTP/1.1 \(status)</D:status></D:response>"
}

/// The look whether something is there.
func look(_ target: String, _ answer: String) -> Exchange { Exchange("PROPFIND \(target)", ["Depth: 0"], answer) }

/// For a text without "." and "..".
func path(_ text: String) -> VFSPath {
    try! VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
}

func secret(_ text: String) -> Secret { Secret(bytes: Array(text.utf8)) }

/// Plays the exchanges to `body`, with the root at `/dav/` or `root`. Reports what the server has seen before what the client
/// made of it.
func play(
    _ exchanges: [Exchange], root: String = "dav", profile: WebDAVProfile = .generic, refusesBackslash: Bool = false,
    _ body: (WebDAVFileSystem) async throws -> Void
) async throws {
    try await withServer(exchanges) { port in
        try await withFiles(port, root, profile, refusesBackslash, body)
    }
}

/// Plays `Fixtures/transcripts/http/<name>.transcript`, with the root at `/dav/`.
func play(fixture name: String, _ body: (WebDAVFileSystem) async throws -> Void) async throws {
    try await withServer(HTTPTranscriptServer(fixture: "http/\(name).transcript")) { port in
        try await withFiles(port, "dav", .generic, false, body)
    }
}

private func withFiles(
    _ port: UInt16, _ root: String, _ profile: WebDAVProfile, _ refusesBackslash: Bool,
    _ body: (WebDAVFileSystem) async throws -> Void
) async throws {
    let client = try WebDAVClient(configuration(port: port, root: root)) { secret("password") }
    let files = WebDAVFileSystem(
        id: .local, client: client, profile: profile, hasFreeSpace: true, refusesBackslash: refusesBackslash,
        uploadName: { "new" }, uploadPause: .milliseconds(1))
    defer { files.disconnect() }
    try await body(files)
}

func withServer(_ exchanges: [Exchange], _ body: (UInt16) async throws -> Void) async throws {
    // A script needs a step. Without one nothing may be sent, and nobody listens at port 1.
    let server =
        exchanges.isEmpty
        ? nil : try HTTPTranscriptServer(name: "inline", text: exchanges.map(\.text).joined(separator: "\n"))
    try await withServer(server, body)
}

func withServer(_ server: HTTPTranscriptServer?, _ body: (UInt16) async throws -> Void) async throws {
    let result: Result<Void, any Error>
    do { result = .success(try await body(server?.port ?? 1)) } catch { result = .failure(error) }
    try await server?.finish()
    try result.get()
}

func configuration(port: UInt16, root: String = "dav") -> WebDAVConfiguration {
    WebDAVConfiguration(url: URL(string: "http://127.0.0.1:\(port)/\(root)")!, user: "demo")
}
