import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// The test bucket of the product owner at a real provider (testing.md tier L9).
struct CloudBucket {
    let name, region, accessKeyID: String
    let secretKey: Secret
    let sessionToken: Secret?

    /// nil unless every variable of this provider is there. Nothing is taken from those of another.
    static func aws(in environment: [String: String]) -> CloudBucket? {
        CloudBucket(
            environment, name: "CFM_TEST_AWS_BUCKET", region: "CFM_TEST_AWS_REGION", accessKeyID: "AWS_ACCESS_KEY_ID",
            secretKey: "AWS_SECRET_ACCESS_KEY", sessionToken: "AWS_SESSION_TOKEN")
    }

    static func b2(in environment: [String: String]) -> CloudBucket? {
        CloudBucket(
            environment, name: "CFM_TEST_B2_BUCKET", region: "CFM_TEST_B2_REGION", accessKeyID: "CFM_TEST_B2_KEY_ID",
            secretKey: "CFM_TEST_B2_APPLICATION_KEY")
    }

    private init?(
        _ environment: [String: String], name: String, region: String, accessKeyID: String, secretKey: String,
        sessionToken: String? = nil
    ) {
        func value(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
        guard let bucket = value(name), let region = value(region), let accessKeyID = value(accessKeyID),
            let secretKey = value(secretKey)
        else { return nil }
        self.name = bucket
        self.region = region
        self.accessKeyID = accessKeyID
        self.secretKey = Secret(bytes: secretKey.utf8)
        self.sessionToken = sessionToken.flatMap(value).map { Secret(bytes: $0.utf8) }
    }
}

/// A failed expectation prints the values in it. The key ID is not to be in the log of a run against a provider.
extension S3Configuration: CustomStringConvertible, CustomReflectable {
    public var description: String { "S3Configuration(\(endpoint.host() ?? ""), region: \(region))" }
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
extension RequestSigner: CustomStringConvertible, CustomReflectable {
    public var description: String { "RequestSigner" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// A store that the tests of `Cloud_S3_` can run against. Only `aws` and `backblaze` lead out of this machine.
struct CloudStore {
    var configuration: S3Configuration
    let bucket: String
    let secretKey: Secret
    let sessionToken: Secret?
    /// A delete by name leaves the versions of the object, so the clean-up removes them one by one.
    let keepsVersions: Bool
    /// The bucket is there for these tests alone.
    let isOwnBucket: Bool

    private init(
        _ configuration: S3Configuration, bucket: String, secretKey: Secret, sessionToken: Secret? = nil,
        keepsVersions: Bool, isOwnBucket: Bool
    ) {
        self.configuration = configuration
        self.configuration.bucket = bucket
        self.configuration.usesSessionToken = sessionToken != nil
        self.bucket = bucket
        self.secretKey = secretKey
        self.sessionToken = sessionToken
        self.keepsVersions = keepsVersions
        self.isOwnBucket = isOwnBucket
    }

    /// `region` is another one than that of the bucket in the test of its correction.
    static func aws(_ bucket: CloudBucket, region: String? = nil) throws -> CloudStore {
        let region = region ?? bucket.region
        var configuration = S3Configuration(
            endpoint: try #require(URL(string: "https://s3.\(region).amazonaws.com")), region: region,
            accessKeyID: bucket.accessKeyID)
        configuration.usesPathStyle = false
        return CloudStore(
            configuration, bucket: bucket.name, secretKey: bucket.secretKey, sessionToken: bucket.sessionToken,
            keepsVersions: false, isOwnBucket: true)
    }

    static func backblaze(_ bucket: CloudBucket) throws -> CloudStore {
        let configuration = S3Configuration(
            endpoint: try #require(URL(string: "https://s3.\(bucket.region).backblazeb2.com")), region: bucket.region,
            accessKeyID: bucket.accessKeyID)
        return CloudStore(
            configuration, bucket: bucket.name, secretKey: bucket.secretKey, keepsVersions: true, isOwnBucket: true)
    }

    static func local(_ server: TestServer, keepsVersions: Bool) throws -> CloudStore {
        let address = try #require(TestEndpoints.current.value(for: server.key))
        let port = try #require(address.split(separator: ":").last)
        let configuration = S3Configuration(
            endpoint: try #require(URL(string: "http://127.0.0.1:\(port)")),
            accessKeyID: try #require(TestEndpoints.s3AccessKey))
        let secretKey = Secret(bytes: try #require(TestEndpoints.s3SecretKey).utf8)
        return CloudStore(
            configuration, bucket: "cfmtest", secretKey: secretKey, keepsVersions: keepsVersions, isOwnBucket: false)
    }

    /// Everything that the tests write is in a folder of this name and a UUID.
    static let folderPrefix = "cfm-cloud-"

    /// Connects as the app does with a key for one bucket, and gives `body` a folder of its own.
    func withFolder(
        sizes: PartSizes = PartSizes(), _ body: (S3FileSystem, VFSPath) async throws -> Void
    ) async throws {
        let files = try await S3FileSystem.connect(configuration, id: .connection(UUID()), sizes: sizes) { request in
            request.kind == .s3SessionToken ? sessionToken ?? secretKey : secretKey
        }
        defer { files.disconnect() }
        if isOwnBucket {
            let holdsOther = try await holdsOtherObjects(files.client, bucket: bucket)
            try #require(!holdsOther, "the bucket holds something that is not from these tests: name an empty one")
        }
        let folder = path("\(bucket)/\(Self.folderPrefix)\(UUID().uuidString)")
        try await withCleanup {
            try await files.createDirectory(folder)
            try await body(files, folder)
        } cleanup: {
            if keepsVersions {
                try await removeVersions(files.client, in: folder)
            } else {
                try await removeObjects(files.client, in: folder)
            }
        }
    }
}

/// Whether there is a key that does not begin with `folderPrefix`. Asks for one key before those and one after them.
func holdsOtherObjects(_ client: S3Client, bucket: String) async throws -> Bool {
    func firstKey(after start: String?) async throws -> Data? {
        var token: String?
        repeat {
            var request = S3Request(method: "GET", bucket: Data(bucket.utf8))
            request.query = [("list-type", Data("2".utf8)), ("max-keys", Data("1".utf8))]
            if let start { request.query.append(("start-after", Data(start.utf8))) }
            if let token { request.query.append(("continuation-token", Data(token.utf8))) }
            let page = try ObjectListing(await client.document(request))
            if let key = page.objects.first?.key { return key }
            token = page.nextToken
        } while token != nil
        return nil
    }
    guard let first = try await firstKey(after: nil) else { return false }
    guard first.starts(with: Data(CloudStore.folderPrefix.utf8)) else { return true }
    // "~" comes after every digit and letter of a UUID.
    return try await firstKey(after: CloudStore.folderPrefix + "~") != nil
}

/// Removes every version and hide marker below the folder. The rest of the list comes when the first part is gone.
private func removeVersions(_ client: S3Client, in folder: VFSPath) async throws {
    let place = try #require(Place(folder))
    for _ in 0..<20 {
        var request = S3Request(method: "GET", bucket: place.bucket)
        request.query = [("versions", Data()), ("prefix", place.prefix)]
        let list = try XMLTree(await client.document(request), root: "ListVersionsResult")
        let versions = try (list.all("Version") + list.all("DeleteMarker")).map {
            (key: Data(try $0.required("Key").utf8), id: Data(try $0.required("VersionId").utf8))
        }
        if versions.isEmpty { return }
        // Should a server not look at the prefix.
        try #require(versions.allSatisfy { $0.key.starts(with: place.prefix) } as Bool, "another folder was listed")
        try await inParallel(versions) { version in
            var request = Place(bucket: place.bucket, key: version.key).request("DELETE")
            request.query = [("versionId", version.id)]
            try await client.head(request)
        }
    }
    Issue.record("versions are left below the tests' own folder")
}

// MARK: - The tests

/// 20 MiB in four parts.
func useUploadInParts(_ files: S3FileSystem, in folder: VFSPath) async throws {
    let content = SeededContent(seed: 20).bytes(at: 0, count: 20 << 20)
    let file = try folder.appending("file")
    try await files.writeFile(file, content, options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
    // Only the ETag of an upload in parts has their number.
    let tag = try await files.stat(file, followSymlinks: false).backendSpecific["etag"]
    #expect(tag?.hasSuffix("-4\"") == true, "\(tag ?? "no ETag")")
    let isSame = try await files.readAll(file) == content
    #expect(isSame)
}

/// With one DeleteObjects.
func useRemovalOfMany(_ files: S3FileSystem, in folder: VFSPath) async throws {
    let paths = try ["a", "b +&<é", "c"].map { try folder.appending($0) }
    try await inParallel(paths) { try await files.writeFile($0, Data([1])) }
    let missing = try folder.appending("missing")
    #expect(try await files.removeMany(paths + [missing]) == [:])
    #expect(try await files.entries(folder) == [])
}

/// An upload that is broken off goes on after the parts that the store holds.
func useResume(_ files: S3FileSystem, in folder: VFSPath) async throws {
    let content = SeededContent(seed: 21).bytes(at: 0, count: 11 << 20)
    let size = UInt64(content.count)
    let file = try folder.appending("file")
    let first = try await files.openWrite(file, options: WriteOptions(mode: .create, expectedSize: size))
    try await first.write(Data(content.prefix(6 << 20)))
    await first.abort()
    let id = try #require(await first.uploadID)
    let held = UInt64(5 << 20)
    #expect(try await files.resumableWriteOffset(file, uploadID: id) == held)

    let second = try await files.openWrite(
        file, options: WriteOptions(mode: .resume(at: held), expectedSize: size, uploadID: id))
    try await second.write(Data(content.dropFirst(Int(held))))
    try await second.finish()
    let isSame = try await files.readAll(file) == content
    #expect(isSame)
    #expect(try await files.resumableWriteOffset(file, uploadID: id) == nil)

    // One that is given up leaves nothing.
    let other = try folder.appending("other")
    let third = try await files.openWrite(other, options: WriteOptions(mode: .create, expectedSize: size))
    try await third.write(Data(content.prefix(6 << 20)))
    await third.abort()
    let given = try #require(await third.uploadID)
    await (try files.openWrite(other, options: WriteOptions(mode: .truncate, uploadID: given))).abort()
    #expect(try await files.resumableWriteOffset(other, uploadID: given) == nil)
}

/// As for an object above 5 GiB. The copy keeps what describes the object.
func useCopyInRanges(_ files: S3FileSystem, in folder: VFSPath) async throws {
    let content = SeededContent(seed: 22).bytes(at: 0, count: 11 << 20)
    let file = try folder.appending("a +%é")
    var request = try #require(Place(file)).request("PUT")
    request.headers = [("Content-Type", "text/x-test"), ("x-amz-meta-note", "kept")]
    request.body = content
    try await files.client.head(request)

    let copy = try folder.appending("copy")
    let done = Recorder<UInt64>()
    try await files.copyWithinFileSystem(file, to: copy) { done.append($0) }
    #expect(done.values == [5 << 20, 10 << 20, 11 << 20])
    let isSame = try await files.readAll(copy) == content
    #expect(isSame)
    let head = try await files.client.head(try #require(Place(copy)).request("HEAD"))
    #expect(head["Content-Type"] == "text/x-test")
    #expect(head["x-amz-meta-note"] == "kept")
}
