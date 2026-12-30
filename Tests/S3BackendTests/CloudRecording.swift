import Diagnostics
import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// The XML answers of a provider without what belongs to an account, for `Fixtures/s3/` (testing.md section 5).
enum CloudRecording {
    struct Refused: Error, Equatable { let name: String }

    /// nil unless `CFM_TEST_S3_RECORDINGS` names a folder.
    static var directory: URL? {
        ProcessInfo.processInfo.environment["CFM_TEST_S3_RECORDINGS"].flatMap {
            $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
        }
    }

    /// `secrets` may be nowhere in the result. Throws `Refused` if one is, or something like the number of an account.
    static func redacted(_ document: String, name: String, bucket: String, secrets: [String]) throws -> String {
        var text = document
        func replace(_ pattern: String, _ replacement: String) {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        for element in [
            "ID", "DisplayName", "RequestId", "HostId", "AWSAccessKeyId", "SignatureProvided", "StringToSign",
            "StringToSignBytes", "CanonicalRequest", "CanonicalRequestBytes", "UploadId", "NextContinuationToken",
            "ContinuationToken", "Token-0",
        ] {
            replace("<\(element)>[^<]*</\(element)>", "<\(element)>REDACTED</\(element)>")
        }
        replace("<Location>(https?)://[^/<]*", "<Location>$1://s3.example")
        replace("<Endpoint>[^<]*", "<Endpoint>s3.example")
        replace("arn:aws[^\\s<]*", "REDACTED")
        text = text.replacingOccurrences(of: bucket, with: "examplebucket")
        let holdsSecret = (secrets + [bucket]).contains { !$0.isEmpty && text.contains($0) }
        // A UUID can end in twelve digits.
        let withoutFolder = text.replacingOccurrences(
            of: "\(CloudStore.folderPrefix)[0-9A-F-]{36}", with: "", options: .regularExpression)
        guard !holdsSecret, withoutFolder.range(of: "\\b[0-9]{12}\\b", options: .regularExpression) == nil else {
            throw Refused(name: name)
        }
        return text
    }
}

/// Sends the requests below the folder and writes the answers.
struct CloudRecorder {
    let store: CloudStore
    let folder: Place
    let directory: URL
    private let transport = HTTPTransport()

    init(_ store: CloudStore, _ folder: VFSPath, to directory: URL) throws {
        self.store = store
        self.folder = try #require(Place(folder))
        self.directory = directory
    }

    func record(wrongRegion: String? = nil) async throws {
        defer { transport.invalidate() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let list = [("list-type", Data("2".utf8)), ("encoding-type", Data("url".utf8)), ("prefix", folder.prefix)]
        func named(_ name: String) -> Place {
            Place(bucket: folder.bucket, key: folder.prefix + Data(name.utf8))
        }
        func request(_ method: String, _ place: Place, _ query: [(String, String)] = []) -> S3Request {
            var request = place.request(method)
            request.query = query.map { ($0.0, Data($0.1.utf8)) }
            return request
        }
        // Garage copies no part below 5 MiB.
        for (name, size) in [("a b+å.txt", 1), ("inner/file", 1), ("plain.txt", 5 << 20)] {
            var put = request("PUT", named(name))
            put.body = Data(count: size)
            _ = try await send(put)
        }

        var listing = S3Request(method: "GET", bucket: folder.bucket)
        listing.query = list + [("max-keys", Data("2".utf8))]
        try await write("ListObjectsV2-page", listing)
        listing.query = list + [("delimiter", Data("/".utf8))]
        try await write("ListObjectsV2-delimiter", listing)
        listing.query = list.dropLast() + [("prefix", folder.prefix + Data("none/".utf8))]
        try await write("ListObjectsV2-empty", listing)

        var copy = request("PUT", named("copy"))
        copy.headers = [named("plain.txt").copySource]
        try await write("CopyObject", copy)

        let parts = named("parts")
        let id = try uploadID(
            Data(try await write("CreateMultipartUpload", request("POST", parts, [("uploads", "")])).utf8))
        var part = request("PUT", parts, [("uploadId", id), ("partNumber", "1")])
        part.headers = [named("plain.txt").copySource]
        let etag = try resultETag(Data(try await write("UploadPartCopy", part).utf8))
        try await write("ListParts", request("GET", parts, [("uploadId", id)]))
        var complete = request("POST", parts, [("uploadId", id)])
        complete.body = completeUploadBody([(1, etag)])
        try await write("CompleteMultipartUpload", complete)

        try await write("Error-NoSuchKey", request("GET", named("none")))
        // The upload has ended, or ends here.
        _ = try await send(request("DELETE", parts, [("uploadId", id)]))
        try await write("Error-NoSuchUpload", request("GET", parts, [("uploadId", id)]))
        listing.query = list
        try await write("Error-WrongSecret", listing, secretKey: Secret(bytes: "wrong".utf8))
        if let wrongRegion { try await write("Error-WrongRegion", listing, region: wrongRegion) }

        let body = try #require(deleteObjectsBody([named("plain.txt").key, named("none").key]))
        var delete = S3Request(method: "POST", bucket: folder.bucket, query: [("delete", Data())], body: body)
        delete.headers = [("Content-MD5", Digest.of(body, .md5).base64EncodedString())]
        try await write("DeleteObjects", delete)
    }

    /// Returns the answer as it came.
    @discardableResult
    private func write(
        _ name: String, _ request: S3Request, region: String? = nil, secretKey: Secret? = nil
    ) async throws -> String {
        let (status, body) = try await send(request, region: region, secretKey: secretKey)
        let document = String(decoding: body, as: UTF8.self)
        let secrets = [store.secretKey, store.sessionToken].compactMap { secret in
            secret?.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        }
        let text = try CloudRecording.redacted(
            document, name: name, bucket: store.bucket, secrets: secrets + [store.configuration.accessKeyID])
        try Data(text.utf8).write(to: directory.appending(path: "\(name)-\(status).xml"))
        return document
    }

    /// `S3Client` keeps the document of an error to itself.
    private func send(
        _ request: S3Request, region: String? = nil, secretKey: Secret? = nil
    ) async throws -> (status: Int, body: Data) {
        let region = region ?? store.configuration.region
        let address = try S3Address(store.configuration, bucket: request.bucket, key: request.key, region: region)
        let query = encodedQuery(request.query)
        let signer = RequestSigner(
            accessKeyID: store.configuration.accessKeyID, secretKey: secretKey ?? store.secretKey,
            sessionToken: store.sessionToken)
        let added = signer.headers(
            method: request.method, path: address.path, query: query,
            headers: request.headers + [("host", address.host)],
            bodyHash: hexadecimal(Digest.of(request.body ?? Data(), .sha256)), region: region,
            now: Timestamp(
                seconds: Int64(Date().timeIntervalSince1970), nanoseconds: 0, precision: .second, zoneKnown: true))
        let text = "\(address.scheme)://\(address.host)\(address.path)" + (query.isEmpty ? "" : "?\(query)")
        var message = HTTPRequest(
            request.method, try #require(URL(string: text, encodingInvalidCharacters: false)),
            headers: Dictionary((request.headers + added).map { ($0.name, $0.value) }) { _, last in last },
            body: request.body.map { .data($0) })
        message.followsRedirects = false
        // As `S3Client` does.
        if request.method == "POST", request.body != nil { message.headers["Content-Type"] = "application/xml" }
        let response = try await transport.send(message)
        var body = Data()
        while let part = try await response.body.read(upTo: 64 << 10) { body += part }
        return (response.status, body)
    }
}
