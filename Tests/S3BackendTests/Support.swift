import Diagnostics
import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// One request and its answer in an HTTP transcript.
struct Exchange {
    let text: String

    init(_ request: String, headers: [String] = [], body: String? = nil, _ answer: String) {
        // AWS reads the body of a form as a part of the query that is signed, and URLSession calls every body a form.
        let headers = headers + (request.hasPrefix("POST") && body != nil ? ["Content-Type: application/xml"] : [])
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

/// Its clock stands at 2001-09-09 unless another is given.
func client(
    _ configuration: S3Configuration, secret: String = "any",
    now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_000_000_000) }
) -> S3Client {
    let signer = RequestSigner(
        accessKeyID: configuration.accessKeyID, secretKey: Secret(bytes: Array(secret.utf8)), sessionToken: nil)
    return S3Client(configuration, signer: signer, transport: HTTPTransport(), now: now)
}

/// Plays the exchanges to `body`. Reports what the server has seen before what the client made of it.
func play(
    _ exchanges: [Exchange], bucket: String? = nil, sendsACLHeaders: Bool = false, sizes: PartSizes = PartSizes(),
    _ body: (S3FileSystem) async throws -> Void
) async throws {
    // A script needs a step. Without one nothing may be sent, and nobody listens at port 1.
    let server =
        exchanges.isEmpty
        ? nil : try HTTPTranscriptServer(name: "inline", text: exchanges.map(\.text).joined(separator: "\n"))
    var configuration = configuration(port: server?.port ?? 1)
    configuration.bucket = bucket
    configuration.sendsACLHeaders = sendsACLHeaders
    try await play(server, configuration, sizes, body)
}

/// Plays `Fixtures/transcripts/http/<name>.transcript`.
func play(fixture name: String, _ body: (S3FileSystem) async throws -> Void) async throws {
    let server = try HTTPTranscriptServer(fixture: "http/\(name).transcript")
    try await play(server, configuration(port: server.port), PartSizes(), body)
}

private func play(
    _ server: HTTPTranscriptServer?, _ configuration: S3Configuration, _ sizes: PartSizes,
    _ body: (S3FileSystem) async throws -> Void
) async throws {
    let files = S3FileSystem(id: .local, client: client(configuration), sizes: sizes)
    let result: Result<Void, any Error>
    do { result = .success(try await body(files)) } catch { result = .failure(error) }
    try await server?.finish()
    files.disconnect()
    try result.get()
}

// MARK: - Test servers

enum Addressing { case pathStyle, virtualHosted }

/// With a folder of its own in the bucket.
func withFolder(
    _ server: TestServer, _ addressing: Addressing = .pathStyle, sizes: PartSizes = PartSizes(),
    _ body: (S3FileSystem, VFSPath) async throws -> Void
) async throws {
    let files = try await connect(server, addressing, sizes: sizes)
    defer { files.disconnect() }
    #expect(try await files.entries(.root).map(\.name.display).contains("cfmtest"))
    try await inFolder(of: files, bucket: "cfmtest", body)
}

func inFolder(
    of files: S3FileSystem, bucket: String, _ body: (S3FileSystem, VFSPath) async throws -> Void
) async throws {
    let folder = path("\(bucket)/basics-\(UUID().uuidString)")
    try await files.createDirectory(folder)
    try await withCleanup {
        try await body(files, folder)
    } cleanup: {
        try await removeObjects(files.client, in: folder)
    }
}

/// By key: a folder without a marker is gone with its last object, but SeaweedFS goes on listing it, so that a walk
/// through the folders fails.
func removeObjects(_ client: S3Client, in folder: VFSPath) async throws {
    let place = try #require(Place(folder))
    var keys: [Data] = []
    var token: String?
    repeat {
        var request = S3Request(method: "GET", bucket: place.bucket)
        request.query = [
            ("list-type", Data("2".utf8)), ("encoding-type", Data("url".utf8)), ("prefix", place.prefix),
        ]
        if let token { request.query.append(("continuation-token", Data(token.utf8))) }
        let page = try ObjectListing(await client.document(request))
        keys += page.objects.map(\.key)
        token = page.nextToken
    } while token != nil
    try await inParallel(keys) { try await client.head(Place(bucket: place.bucket, key: $0).request("DELETE")) }
}

func inParallel<Item: Sendable>(_ items: [Item], _ body: @escaping @Sendable (Item) async throws -> Void) async throws {
    try await withThrowingTaskGroup { group in
        for worker in 0..<16 {
            group.addTask {
                for index in stride(from: worker, to: items.count, by: 16) { try await body(items[index]) }
            }
        }
        try await group.waitForAll()
    }
}

func localConfiguration(_ server: TestServer, _ addressing: Addressing = .pathStyle) throws -> S3Configuration {
    let address = try #require(TestEndpoints.current.value(for: server.key))
    let port = try #require(address.split(separator: ":").last)
    let host = addressing == .pathStyle ? "127.0.0.1" : "s3.localhost"
    var configuration = S3Configuration(
        endpoint: try #require(URL(string: "http://\(host):\(port)")),
        accessKeyID: try #require(TestEndpoints.s3AccessKey))
    configuration.usesPathStyle = addressing == .pathStyle
    return configuration
}

func connect(
    _ server: TestServer, _ addressing: Addressing = .pathStyle, id: FileSystemID = .connection(UUID()),
    limits: S3TimeLimits = S3TimeLimits(), secret: String? = nil, sizes: PartSizes = PartSizes()
) async throws -> S3FileSystem {
    let configuration = try localConfiguration(server, addressing)
    let key = try secret ?? #require(TestEndpoints.s3SecretKey)
    return try await S3FileSystem.connect(configuration, id: id, limits: limits, sizes: sizes) { _ in
        Secret(bytes: Array(key.utf8))
    }
}
