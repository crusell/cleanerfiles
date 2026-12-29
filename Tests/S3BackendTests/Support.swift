import Diagnostics
import Foundation
import HTTPTransport
import TestSupport
import VFS

@testable import S3Backend

/// One request and its answer in an HTTP transcript.
struct Exchange {
    let text: String

    init(_ request: String, headers: [String] = [], body: String? = nil, _ answer: String) {
        text =
            "C: \(request) HTTP/1.1\nC: Authorization: *\nC: Accept-Encoding: identity\n"
            + headers.map { "C: \($0)\n" }.joined() + "C:\n"
            + (body.map { "C: \($0)\n" } ?? "") + answer
    }
}

func reply(_ document: String) -> String {
    "S: HTTP/1.1 200 OK\nS: Content-Type: application/xml\nS: Content-Length: {length}\nS:\nS: \(document)\n"
}

func refusal(_ status: Int, _ code: String, _ more: String = "") -> String {
    "S: HTTP/1.1 \(status) No\nS: Content-Type: application/xml\nS: Content-Length: {length}\nS:\n"
        + "S: <Error><Code>\(code)</Code>\(more)</Error>\n"
}

/// An answer without a body.
func status(_ status: Int) -> String {
    "S: HTTP/1.1 \(status) Any\n" + (status == 204 ? "" : "S: Content-Length: 0\n") + "S:\n"
}

func listing(_ keys: [String], folders: [String] = [], next: String? = nil) -> String {
    "<ListBucketResult><EncodingType>url</EncodingType><IsTruncated>\(next != nil)</IsTruncated>"
        + (next.map { "<NextContinuationToken>\($0)</NextContinuationToken>" } ?? "")
        + keys.map { "<Contents><Key>\($0)</Key><Size>1</Size></Contents>" }.joined()
        + folders.map { "<CommonPrefixes><Prefix>\($0)</Prefix></CommonPrefixes>" }.joined() + "</ListBucketResult>"
}

/// For a text without "." and "..".
func path(_ text: String) -> VFSPath {
    try! VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
}

func configuration(port: UInt16) -> S3Configuration {
    S3Configuration(endpoint: URL(string: "http://127.0.0.1:\(port)")!, accessKeyID: "user")
}

/// Its clock stands at 2001-09-09.
func client(_ configuration: S3Configuration) -> S3Client {
    let signer = RequestSigner(
        accessKeyID: configuration.accessKeyID, secretKey: Secret(bytes: Array("any".utf8)), sessionToken: nil)
    return S3Client(
        configuration, signer: signer, transport: HTTPTransport(), now: { Date(timeIntervalSince1970: 1_000_000_000) })
}

/// Plays the exchanges to `body`. Reports what the server has seen before what the client made of it.
func play(
    _ exchanges: [Exchange], bucket: String? = nil, sendsACLHeaders: Bool = false,
    _ body: (S3FileSystem) async throws -> Void
) async throws {
    // A script needs a step. Without one nothing may be sent, and nobody listens at port 1.
    let server =
        exchanges.isEmpty
        ? nil : try HTTPTranscriptServer(name: "inline", text: exchanges.map(\.text).joined(separator: "\n"))
    var configuration = configuration(port: server?.port ?? 1)
    configuration.bucket = bucket
    configuration.sendsACLHeaders = sendsACLHeaders
    let files = S3FileSystem(id: .local, client: client(configuration))
    let result: Result<Void, any Error>
    do { result = .success(try await body(files)) } catch { result = .failure(error) }
    try await server?.finish()
    files.disconnect()
    try result.get()
}
