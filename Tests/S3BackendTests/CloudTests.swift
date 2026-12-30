import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// Against the test bucket at AWS (testing.md tier L9). Skipped without its four variables. With `AWS_SESSION_TOKEN` the
/// requests carry that token too.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled("no AWS test bucket") { AWSBucket.current != nil })
struct Cloud_S3_Signing {
    @Test func files() async throws { try await withFolder(useFiles) }
    @Test func storedBytes() async throws { try await withFolder(useCodedObject) }

    /// The endpoint and the signature start with that region, and the answer of the store corrects both.
    @Test func aWrongRegionIsCorrected() async throws {
        let region = try #require(AWSBucket.current).region
        try await withFolder(region: region == "us-east-1" ? "eu-west-1" : "us-east-1", useFiles)
    }

    @Test func uploadInParts() async throws {
        try await withFolder(sizes: PartSizes(part: 5 << 20)) { files, folder in
            let content = SeededContent(seed: 20).bytes(at: 0, count: 20 << 20)
            let file = try folder.appending("file")
            try await files.writeFile(
                file, content, options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
            // Only the ETag of an upload in parts has their number.
            let tag = try await files.stat(file, followSymlinks: false).backendSpecific["etag"]
            #expect(tag?.hasSuffix("-4\"") == true, "\(tag ?? "no ETag")")
            #expect(try await files.readAll(file) == content)
        }
    }

    private func withFolder(
        region: String? = nil, sizes: PartSizes = PartSizes(), _ body: (S3FileSystem, VFSPath) async throws -> Void
    ) async throws {
        let bucket = try #require(AWSBucket.current)
        let region = region ?? bucket.region
        var configuration = S3Configuration(
            endpoint: try #require(URL(string: "https://s3.\(region).amazonaws.com")), region: region,
            accessKeyID: bucket.accessKeyID)
        configuration.bucket = bucket.name
        configuration.usesPathStyle = false
        configuration.usesSessionToken = bucket.sessionToken != nil
        let files = try await S3FileSystem.connect(configuration, id: .connection(UUID()), sizes: sizes) { request in
            Secret(bytes: (request.kind == .s3SessionToken ? bucket.sessionToken ?? "" : bucket.secretKey).utf8)
        }
        defer { files.disconnect() }
        try await inFolder(of: files, bucket: bucket.name, body)
    }
}

private struct AWSBucket {
    let name, region, accessKeyID, secretKey: String
    let sessionToken: String?

    static var current: AWSBucket? {
        func value(_ name: String) -> String? {
            ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let name = value("CFM_TEST_AWS_BUCKET"), let region = value("CFM_TEST_AWS_REGION"),
            let accessKeyID = value("AWS_ACCESS_KEY_ID"), let secretKey = value("AWS_SECRET_ACCESS_KEY")
        else { return nil }
        return AWSBucket(
            name: name, region: region, accessKeyID: accessKeyID, secretKey: secretKey,
            sessionToken: value("AWS_SESSION_TOKEN"))
    }
}
