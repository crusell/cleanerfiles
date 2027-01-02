import Diagnostics
import Foundation
import HTTPTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// The requests of each operation of protocols.md section 7.3, against scripted answers.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_S3_Operations {
    // MARK: - Listing

    @Test func theRootListsTheBuckets() async throws {
        let buckets = """
            <ListAllMyBucketsResult><Buckets><Bucket><Name>one</Name></Bucket><Bucket><Name>two</Name></Bucket>\
            </Buckets></ListAllMyBucketsResult>
            """
        try await play([Exchange("GET /", reply(buckets))]) { files async throws in
            #expect(try await files.entries(.root).map(\.name.display) == ["one", "two"])
        }
    }

    @Test func theRootOfOneBucketNeedsNoRequest() async throws {
        try await play([], bucket: "one") { files async throws in
            let entries = try await files.entries(.root)
            #expect(entries.map(\.name.display) == ["one"])
            #expect(entries.map(\.kind) == [.directory])
        }
    }

    /// An object "a" and a folder "a/" on different pages: the folder stays.
    @Test func eachPageOfAFolderIsABatch() async throws {
        let first = listing(["d/", "d/0", "d/a", "d/a!"], next: "t/1")
        let second = listing(["d/b"], folders: ["d/a/"])
        try await play([
            Exchange("GET /b?\(Self.query("d%2F", delimiter: true))", reply(first)),
            Exchange("GET /b?continuation-token=t%2F1&\(Self.query("d%2F", delimiter: true))", reply(second)),
        ]) { files async throws in
            var batches: [[String]] = []
            for try await batch in files.list(path("b/d")) { batches.append(batch.map(\.name.display)) }
            #expect(batches == [["0"], ["a", "a!", "b"]] || batches == [["0", "a!"], ["a", "b"]])
        }
    }

    @Test func aFolderWithoutAKeyIsMissing() async throws {
        let list = Exchange("GET /b?\(Self.query("d%2F", delimiter: true))", reply(listing([])))
        try await play([list, Exchange("HEAD /b/d", status(404))]) { files async throws in
            await #expect(throws: VFSError.notFound(path("b/d"))) { try await files.entries(path("b/d")) }
        }
        try await play([list, Exchange("HEAD /b/d", status(200))]) { files async throws in
            await #expect(throws: VFSError.notADirectory(path("b/d"))) { try await files.entries(path("b/d")) }
        }
    }

    @Test func anEmptyBucketAndAFolderWithOnlyAMarkerAreEmpty() async throws {
        try await play([
            Exchange("GET /b?\(Self.query("", delimiter: true))", reply(listing([]))),
            Exchange("GET /b?\(Self.query("d%2F", delimiter: true))", reply(listing(["d/"]))),
        ]) { files async throws in
            #expect(try await files.entries(path("b")) == [])
            #expect(try await files.entries(path("b/d")) == [])
        }
    }

    // MARK: - stat

    @Test func statOfAnObjectIsAHeadAndALookForAFolder() async throws {
        let answer =
            "S: HTTP/1.1 200 OK\nS: Content-Length: 12\nS: Last-Modified: Sun, 06 Nov 1994 08:49:37 GMT\n"
            + "S: ETag: \"e\"\nS: x-amz-storage-class: GLACIER\nS:\n"
        let list = "GET /b?\(Self.query("d%2F%C3%A9%20%2B%2F", most: 1))"
        try await play([Exchange("HEAD /b/d/%C3%A9%20%2B", answer), Exchange(list, reply(listing([])))]) {
            files async throws in
            let entry = try await files.stat(path("b/d/é +"), followSymlinks: true)
            #expect(entry.kind == .file)
            #expect(entry.size == 12)
            #expect(
                entry.modified == Timestamp(seconds: 784_111_777, nanoseconds: 0, precision: .second, zoneKnown: true))
            #expect(entry.backendSpecific == ["etag": "\"e\"", "storageClass": "GLACIER"])
        }
    }

    @Test func statOfAFolderLooksForAKeyInIt() async throws {
        let head = Exchange("HEAD /b/d", status(404))
        let list = "GET /b?\(Self.query("d%2F", most: 1))"
        try await play([head, Exchange(list, reply(listing(["d/x"])))]) { files async throws in
            #expect(try await files.stat(path("b/d"), followSymlinks: true).kind == .directory)
        }
        try await play([head, Exchange(list, reply(listing([])))]) { files async throws in
            await #expect(throws: VFSError.notFound(path("b/d"))) {
                try await files.stat(path("b/d"), followSymlinks: true)
            }
        }
    }

    @Test func statOfABucketListsOneKey() async throws {
        let list = "GET /b?\(Self.query("", most: 1))"
        try await play([Exchange(list, reply(listing([])))]) { files async throws in
            #expect(try await files.stat(path("b"), followSymlinks: true).kind == .directory)
            #expect(try await files.stat(.root, followSymlinks: true).kind == .directory)
        }
        try await play([Exchange(list, refusal(404, "NoSuchBucket"))]) { files async throws in
            await #expect(throws: VFSError.notFound(path("b"))) {
                try await files.stat(path("b"), followSymlinks: true)
            }
        }
    }

    /// An object "a" beside a folder "a/": the name is the folder's, as in a listing.
    @Test func statOfASharedNameIsTheFolder() async throws {
        try await play([Exchange("HEAD /b/a", status(200)), Self.folder("a", "a/x")]) { files async throws in
            let entry = try await files.stat(path("b/a"), followSymlinks: true)
            #expect(entry.kind == .directory)
            #expect(entry.size == nil)
        }
    }

    /// Its entries are buckets, which are neither made nor removed.
    @Test func onlyTheRootIsReadOnly() async throws {
        try await play([]) { files async throws in
            #expect(files.capabilities(at: .root).readOnly)
            #expect(!files.capabilities(at: path("b")).readOnly)
            #expect(!files.capabilities(at: path("b/d")).readOnly)
        }
    }

    // MARK: - Reading

    private static let get = "GET /b/f?response-content-encoding=identity"
    private static func bytes(_ status: String, _ text: String, _ headers: String = "") -> String {
        "S: HTTP/1.1 \(status)\n\(headers)S: Content-Type: a/b\nS: Content-Length: {length}\nS:\nS: \(text)\n"
    }

    @Test func aReadFromTheStartAsksForTheStoredBytes() async throws {
        try await play([Exchange(Self.get, Self.bytes("200 OK", "hello", "S: Content-Encoding: identity\n"))]) {
            files async throws in
            #expect(try await files.readAll(path("b/f")) == Data("hello\r\n".utf8))
        }
    }

    @Test func aReadAtAnOffsetAsksForARange() async throws {
        let range = "S: Content-Range: bytes 2-6/7\n"
        try await play([
            Exchange(Self.get, headers: ["Range: bytes=2*"], Self.bytes("206 Partial Content", "llo", range))
        ]) { files async throws in
            #expect(try await read(files, 2) == "llo\r\n")
        }
        try await play([Exchange(Self.get, refusal(416, "InvalidRange"))]) { files async throws in
            #expect(try await read(files, 7) == "")
        }
    }

    /// Garage gives a range of the coded bytes, which `URLSession` cannot decode, and a server may ignore the range.
    @Test(arguments: [
        bytes("206 Partial Content", "llo", "S: Content-Range: bytes 2-6/7\nS: Content-Encoding: gzip\n"),
        bytes("200 OK", "hello"),
    ])
    func aRangeOfOtherBytesIsReadFromTheStart(answer: String) async throws {
        try await play([
            Exchange(Self.get, headers: ["Range: bytes=2*"], answer),
            Exchange(Self.get, Self.bytes("200 OK", "hello")),
        ]) { files async throws in
            #expect(try await read(files, 2) == "llo\r\n")
        }
    }

    @Test func anObjectThatComesDecodedIsRefused() async throws {
        let answer = Exchange(Self.get, Self.bytes("200 OK", "not the stored bytes", "S: Content-Encoding: br\n"))
        #if canImport(Darwin)
            let answers = [answer]
        #else
            // The first request asks for a range.
            let answers = [answer, answer]
        #endif
        try await play(answers) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "read object with a content encoding")) {
                _ = try await files.openRead(path("b/f"), offset: 0)
            }
        }
    }

    @Test func aFolderCannotBeRead() async throws {
        let list = "GET /b?\(Self.query("f%2F", most: 1))"
        try await play([
            Exchange(Self.get, refusal(404, "NoSuchKey")), Exchange(list, reply(listing(["f/x"]))),
            Exchange(Self.get, refusal(404, "NoSuchKey")), Exchange(list, reply(listing([]))),
        ]) { files async throws in
            let path = path("b/f")
            await #expect(throws: VFSError.isADirectory(path)) { _ = try await files.openRead(path, offset: 0) }
            await #expect(throws: VFSError.notFound(path)) { _ = try await files.openRead(path, offset: 0) }
        }
    }

    private func read(_ files: S3FileSystem, _ offset: UInt64) async throws -> String {
        let source = try await files.openRead(path("b/f"), offset: offset)
        var data = Data()
        // In small steps, over the end of what was read ahead.
        while let part = try await source.read(upTo: 2) {
            #expect((1...2).contains(part.count))
            data += part
        }
        await source.close()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Writing

    /// The folder check of a path to which something is written.
    private static func folder(_ name: String, _ keys: String...) -> Exchange {
        Exchange("GET /b?\(query("\(name)%2F", most: 1))", reply(listing(keys)))
    }

    @Test func aNewObjectIsOnePut() async throws {
        try await play([
            Exchange("HEAD /b/f", status(404)), Self.folder("f"),
            Exchange(
                "PUT /b/f", headers: ["Content-Length: 5", "no Content-Type", "no x-amz-acl"],
                body: "hello", status(200)),
        ]) { files async throws in
            let sink = try await files.openWrite(path("b/f"), options: WriteOptions(mode: .create, expectedSize: 5))
            try await sink.write(Data("he".utf8))
            try await sink.write(Data("llo".utf8))
            try await sink.finish()
        }
    }

    @Test func anExistingObjectIsReplacedOnlyWhenAsked() async throws {
        try await play(
            [
                Exchange("HEAD /b/f", status(200)),
                Self.folder("f"),
                Exchange("PUT /b/f", headers: ["Content-Length: 0", "x-amz-acl: private"], status(200)),
            ], sendsACLHeaders: true
        ) { files async throws in
            await #expect(throws: VFSError.alreadyExists(path("b/f"))) {
                try await files.writeFile(path("b/f"), Data())
            }
            try await files.writeFile(path("b/f"), Data(), options: WriteOptions(mode: .truncate))
        }
    }

    /// The object would be in no listing.
    @Test func nothingIsWrittenBesideAFolderOfTheSameName() async throws {
        try await play([
            Exchange("HEAD /b/d", status(404)), Self.folder("d", "d/x"),
            Self.folder("d", "d/x"), Exchange("HEAD /b/d", status(404)), Self.folder("d", "d/x"),
            Self.folder("d", "d/x"),
        ]) { files async throws in
            let folder = path("b/d")
            for mode in [WriteOptions.Mode.create, .truncate] {
                await #expect(throws: VFSError.isADirectory(folder)) {
                    try await files.writeFile(folder, Data(), options: WriteOptions(mode: mode))
                }
            }
            await #expect(throws: VFSError.alreadyExists(folder)) {
                try await files.rename(path("b/f"), to: folder, overwrite: false)
            }
            await #expect(throws: VFSError.isADirectory(folder)) {
                try await files.rename(path("b/f"), to: folder, overwrite: true)
            }
        }
    }

    /// A page can be empty although more follow, as after many deleted keys.
    @Test func aFolderIsFoundBehindAnEmptyPage() async throws {
        func pages(most: Int) -> [Exchange] {
            let query = Self.query("d%2F", most: most)
            return [
                Exchange("GET /b?\(query)", reply(listing([], next: "t"))),
                Exchange("GET /b?continuation-token=t&\(query)", reply(listing(["d/x"]))),
            ]
        }
        try await play(pages(most: 1) + pages(most: 2)) { files async throws in
            let folder = path("b/d")
            await #expect(throws: VFSError.isADirectory(folder)) {
                try await files.writeFile(folder, Data(), options: WriteOptions(mode: .truncate))
            }
            await #expect(throws: VFSError.directoryNotEmpty(folder)) { try await files.remove(folder) }
        }
    }

    @Test func aFolderIsAnEmptyObject() async throws {
        try await play([
            Exchange("HEAD /b/d", status(404)), Self.folder("d"),
            Exchange("PUT /b/d/", headers: ["Content-Length: 0"], status(200)),
            Exchange("HEAD /b/d", status(200)), Exchange("HEAD /b/d", status(404)), Self.folder("d", "d/x"),
        ]) { files async throws in
            try await files.createDirectory(path("b/d"))
            // A file, then a folder.
            for _ in 1...2 {
                await #expect(throws: VFSError.alreadyExists(path("b/d"))) {
                    try await files.createDirectory(path("b/d"))
                }
            }
        }
    }

    @Test func nothingIsMadeBesideTheBuckets() async throws {
        try await play([]) { files async throws in
            let bucket = path("new")
            let refusal = VFSError.unsupported(operation: "create bucket")
            await #expect(throws: refusal) { try await files.createDirectory(bucket) }
            await #expect(throws: refusal) { try await files.writeFile(bucket, Data()) }
            await #expect(throws: refusal) { try await files.rename(path("b/f"), to: bucket, overwrite: true) }
            await #expect(throws: refusal) {
                try await files.copyWithinFileSystem(path("b/f"), to: bucket, progress: nil)
            }
            let removal = VFSError.unsupported(operation: "remove bucket")
            for noObject in [VFSPath.root, bucket] {
                await #expect(throws: removal) { try await files.remove(noObject) }
                for isDirectory in [true, false] {
                    await #expect(throws: removal) { try await files.remove(noObject, isDirectory: isDirectory) }
                }
            }
        }
    }

    // MARK: - Copy and rename

    private static let copied = reply("<CopyObjectResult><ETag>\"e\"</ETag></CopyObjectResult>")

    @Test func aCopyIsMadeByTheServer() async throws {
        try await play([
            Exchange("HEAD /b/d/a%20%2B", status(200)),
            Exchange("PUT /c/g", headers: ["x-amz-copy-source: /b/d/a%20%2B"], Self.copied),
        ]) { files async throws in
            try await files.copyWithinFileSystem(path("b/d/a +"), to: path("c/g"), progress: nil)
        }
    }

    @Test func anErrorWithStatus200FailsTheCopy() async throws {
        let answer = reply("<Error><Code>InternalError</Code></Error>")
        try await play([
            Exchange("GET /c?\(Self.query("g%2F", most: 1))", reply(listing([]))), Self.folder("f"),
            Exchange("HEAD /b/f", status(200)), Exchange("PUT /c/g", answer),
        ]) { files async throws in
            // The source stays.
            await #expect(throws: VFSError.serverBusy()) {
                try await files.rename(path("b/f"), to: path("c/g"), overwrite: true)
            }
        }
    }

    @Test func aRenameIsACopyAndADelete() async throws {
        try await play([
            Exchange("HEAD /b/g", status(404)), Self.folder("g"), Self.folder("f"), Exchange("HEAD /b/f", status(200)),
            Exchange("PUT /b/g", Self.copied),
            Exchange("DELETE /b/f", status(204)), Exchange("HEAD /b/g", status(200)),
            Exchange("HEAD /b/g", status(200)), Self.folder("g"),
        ]) { files async throws in
            try await files.rename(path("b/f"), to: path("b/g"), overwrite: false)
            await #expect(throws: VFSError.alreadyExists(path("b/g"))) {
                try await files.rename(path("b/f"), to: path("b/g"), overwrite: false)
            }
            // Onto itself: it must not be removed.
            try await files.rename(path("b/g"), to: path("b/g"), overwrite: true)
        }
    }

    /// The copy goes, so that a repeat does not find it. After an unclear error the source could still be removed later.
    @Test(arguments: [(403, true), (503, true), (500, false)])
    func aRenameThatCannotRemoveTheSourceIsUndone(code: Int, isUndone: Bool) async throws {
        try await play(
            [
                Exchange("HEAD /b/g", status(404)), Self.folder("g"), Self.folder("f"),
                Exchange("HEAD /b/f", status(200)), Exchange("PUT /b/g", Self.copied),
                Exchange("DELETE /b/f", status(code)), Exchange("HEAD /b/f", status(200)),
            ] + (isUndone ? [Exchange("DELETE /b/g", status(204))] : [])
        ) { files async throws in
            await #expect(throws: code == 403 ? VFSError.permissionDenied(path("b/f")) : .serverBusy()) {
                try await files.rename(path("b/f"), to: path("b/g"), overwrite: false)
            }
        }
    }

    /// What was replaced is gone, so the copy stays.
    @Test func aReplacingRenameThatCannotRemoveTheSourceKeepsTheCopy() async throws {
        try await play([
            Self.folder("g"), Self.folder("f"), Exchange("HEAD /b/f", status(200)), Exchange("PUT /b/g", Self.copied),
            Exchange("DELETE /b/f", status(403)),
            Exchange("HEAD /b/f", status(200)),
        ]) { files async throws in
            await #expect(throws: VFSError.permissionDenied(path("b/f"))) {
                try await files.rename(path("b/f"), to: path("b/g"), overwrite: true)
            }
        }
    }

    @Test func aRenameWhoseLastAnswerWasLostIsDone() async throws {
        try await play([
            Self.folder("g"), Self.folder("f"), Exchange("HEAD /b/f", status(200)), Exchange("PUT /b/g", Self.copied),
            Exchange("DELETE /b/f", status(500)),
            Exchange("HEAD /b/f", status(404)),
        ]) { files async throws in
            try await files.rename(path("b/f"), to: path("b/g"), overwrite: true)
        }
    }

    @Test func aFolderIsNotRenamed() async throws {
        try await play([
            Self.folder("e"), Self.folder("d", "d/x"),
            Self.folder("e"), Self.folder("d"), Exchange("HEAD /b/d", status(404)), Self.folder("d"),
        ]) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "rename folder")) {
                try await files.rename(path("b/d"), to: path("b/e"), overwrite: true)
            }
            await #expect(throws: VFSError.notFound(path("b/d"))) {
                try await files.rename(path("b/d"), to: path("b/e"), overwrite: true)
            }
        }
    }

    /// The object of the same name is not what was asked for, so nothing is copied and nothing is deleted.
    @Test(arguments: [true, false]) func aFolderBesideAnObjectIsNotRenamed(overwrite: Bool) async throws {
        try await play(
            (overwrite ? [] : [Exchange("HEAD /b/e", status(404))]) + [Self.folder("e"), Self.folder("a", "a/x")]
        ) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "rename folder")) {
                try await files.rename(path("b/a"), to: path("b/e"), overwrite: overwrite)
            }
        }
    }

    // MARK: - Removing

    @Test func anObjectIsRemoved() async throws {
        try await play([
            Exchange("GET /b?\(Self.query("f%2F", most: 2))", reply(listing([]))), Exchange("HEAD /b/f", status(200)),
            Exchange("DELETE /b/f", status(204)),
        ]) { files async throws in
            try await files.remove(path("b/f"))
        }
    }

    /// No request for the object "d", which a listing leaves out beside the folder.
    @Test func onlyAnEmptyFolderIsRemoved() async throws {
        let list = "GET /b?\(Self.query("d%2F", most: 2))"
        try await play([
            Exchange(list, reply(listing(["d/", "d/x"]))), Exchange(list, reply(listing(["d/x"]))),
            Exchange(list, reply(listing([]))), Exchange("HEAD /b/d", status(404)),
            Exchange(list, reply(listing(["d/"]))), Exchange("DELETE /b/d/", status(204)),
        ]) { files async throws in
            let folder = path("b/d")
            for _ in 1...2 {
                await #expect(throws: VFSError.directoryNotEmpty(folder)) { try await files.remove(folder) }
            }
            await #expect(throws: VFSError.notFound(folder)) { try await files.remove(folder) }
            try await files.remove(folder)
        }
    }

    /// An object "a" beside a folder "a/". What is removed is what the caller names.
    @Test func removalByKindTakesOnlyThatKind() async throws {
        let list = "GET /b?\(Self.query("a%2F", most: 2))"
        try await play([
            // The last child goes. The folder has no marker, so it is gone, and the object stays.
            Exchange("HEAD /b/a/x", status(200)), Exchange("DELETE /b/a/x", status(204)),
            Exchange(list, reply(listing([]))),
            Exchange(list, reply(listing(["a/x"]))),
            // With a marker.
            Exchange(list, reply(listing(["a/"]))), Exchange("DELETE /b/a/", status(204)),
            // The object alone.
            Exchange("HEAD /b/a", status(200)), Exchange("DELETE /b/a", status(204)),
            Exchange("HEAD /b/a", status(404)),
        ]) { files async throws in
            let shared = path("b/a")
            try await files.remove(path("b/a/x"), isDirectory: false)
            await #expect(throws: VFSError.notFound(shared)) { try await files.remove(shared, isDirectory: true) }
            await #expect(throws: VFSError.directoryNotEmpty(shared)) {
                try await files.remove(shared, isDirectory: true)
            }
            try await files.remove(shared, isDirectory: true)
            try await files.remove(shared, isDirectory: false)
            await #expect(throws: VFSError.notFound(shared)) { try await files.remove(shared, isDirectory: false) }
        }
    }

    @Test func manyAreRemovedAThousandAtATime() async throws {
        let names = (0..<1500).map { "f\($0)" }
        let requests = try [names[..<1000], names[1000...]].map { part in
            let body = try #require(deleteObjectsBody(part.map { Data($0.utf8) }))
            return Exchange(
                "POST /b?delete=",
                headers: ["Content-MD5: \(Digest.of(body, .md5).base64EncodedString())"],
                body: String(decoding: body, as: UTF8.self), reply("<DeleteResult></DeleteResult>"))
        }
        try await play(requests) { files async throws in
            #expect(try await files.removeMany(names.map { path("b/\($0)") }) == [:])
        }
    }

    @Test func eachFailureHasItsPath() async throws {
        let answer = reply("<DeleteResult><Error><Key>f</Key><Code>AccessDenied</Code></Error></DeleteResult>")
        try await play([
            // XML cannot hold this one.
            Exchange("DELETE /b/%01", status(204)), Exchange("POST /b?delete=", answer),
        ]) { files async throws in
            let paths = [path("b/f"), path("b/\u{1}"), path("b/g"), path("b")]
            #expect(
                try await files.removeMany(paths) == [
                    paths[0]: .permissionDenied(paths[0]), paths[3]: .unsupported(operation: "remove bucket"),
                ])
        }
        try await play([Exchange("POST /b?delete=", refusal(503, "SlowDown"))]) { files async throws in
            let paths = [path("b/f"), path("b/g")]
            #expect(try await files.removeMany(paths) == [paths[0]: .serverBusy(), paths[1]: .serverBusy()])
        }
    }

    // MARK: - Corrections

    /// The one request of `stat` for a bucket.
    private static func stat(_ bucket: String) -> String { "GET /\(bucket)?\(query("", most: 1))" }

    private static let inEurope = ["Authorization: AWS4-HMAC-SHA256 Credential=user/20010909/eu-1/s3/aws4_request*"]
    private static let inAmerica = [
        "Authorization: AWS4-HMAC-SHA256 Credential=user/20010909/us-east-1/s3/aws4_request*"
    ]

    /// The later requests for the bucket go to the right region at once.
    @Test(arguments: [
        "S: HTTP/1.1 301 Moved Permanently\nS: x-amz-bucket-region: eu-1\nS: Location: /other\nS: Content-Length: 0\nS:\n",
        // Of Amazon for a new bucket, by its documentation.
        "S: HTTP/1.1 307 Temporary Redirect\nS: x-amz-bucket-region: eu-1\nS: Location: /other\nS: Content-Length: 0\nS:\n",
        refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-1</Region>"),
    ])
    func theRegionIsCorrectedOnce(answer: String) async throws {
        try await play([
            Exchange(Self.stat("b"), headers: Self.inAmerica, answer),
            Exchange(Self.stat("b"), headers: Self.inEurope, reply(listing([]))),
            Exchange(Self.stat("b"), headers: Self.inEurope, reply(listing([]))),
            Exchange(Self.stat("c"), headers: Self.inAmerica, answer),
            Exchange(Self.stat("c"), headers: Self.inEurope, answer),
        ]) { files async throws in
            _ = try await files.stat(path("b"), followSymlinks: true)
            _ = try await files.stat(path("b"), followSymlinks: true)
            await #expect(throws: VFSError.self) { try await files.stat(path("c"), followSymlinks: true) }
        }
    }

    @Test(arguments: [
        reply("<LocationConstraint>eu-1</LocationConstraint>"),
        refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-1</Region>"),
    ])
    func afterAHeadTheRegionIsAskedFor(answer: String) async throws {
        for code in [301, 307, 400] {
            try await play([
                Exchange("HEAD /b/f", headers: Self.inAmerica, status(code)), Exchange("GET /b?location=", answer),
                Exchange("HEAD /b/f", headers: Self.inEurope, status(200)),
                Exchange(
                    "GET /b?\(Self.query("f%2F", most: 1))", headers: Self.inEurope, reply(listing([]))),
            ]) { files async throws in
                #expect(try await files.stat(path("b/f"), followSymlinks: true).kind == .file)
            }
        }
    }

    /// A server that names another region each time.
    @Test func aSecondRegionIsNotTried() async throws {
        try await play([
            Exchange(Self.stat("b"), refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-1</Region>")),
            Exchange(Self.stat("b"), refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-2</Region>")),
        ]) { files async throws in
            await #expect(
                throws: VFSError.other(domain: "s3", code: 400, message: "AuthorizationHeaderMalformed")
            ) { try await files.stat(path("b"), followSymlinks: true) }
        }
    }

    /// The clock of a proxy, say, and not of the store.
    @Test func aTimeThatDoesNotHelpIsForgotten() async throws {
        let refused = "S: HTTP/1.1 403 Forbidden\nS: Date: Sun, 09 Sep 2001 02:46:40 GMT\nS: Content-Length: 0\nS:\n"
        try await play([
            Exchange("HEAD /b/f", headers: ["x-amz-date: 20010909T014640Z"], refused),
            Exchange("HEAD /b/f", headers: ["x-amz-date: 20010909T024640Z"], refused),
            Exchange(Self.stat("b"), headers: ["x-amz-date: 20010909T014640Z"], reply(listing([]))),
        ]) { files async throws in
            await #expect(throws: VFSError.permissionDenied(path("b/f"))) {
                try await files.stat(path("b/f"), followSymlinks: true)
            }
            _ = try await files.stat(path("b"), followSymlinks: true)
        }
    }

    @Test func theRegionOfTheBucketListIsCorrected() async throws {
        let buckets = "<ListAllMyBucketsResult><Buckets></Buckets></ListAllMyBucketsResult>"
        try await play([
            Exchange(
                "GET /", headers: Self.inAmerica, refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-1</Region>")),
            Exchange("GET /", headers: Self.inEurope, reply(buckets)),
            Exchange("GET /", headers: Self.inEurope, status(400)),
        ]) { files async throws in
            try await files.check()
            // Without a region there is nothing to ask.
            await #expect(throws: VFSError.other(domain: "s3", code: 400, message: "")) { try await files.check() }
        }
    }

    /// A server must not choose what goes into a header or a host.
    @Test func aRegionThatIsNoNameIsNotUsed() async throws {
        let answer = refusal(400, "AuthorizationHeaderMalformed", "<Region>evil.example/#</Region>")
        try await play([Exchange(Self.stat("b"), answer), Exchange("GET /b?location=", answer)]) { files async throws in
            await #expect(
                throws: VFSError.other(domain: "s3", code: 400, message: "AuthorizationHeaderMalformed")
            ) { try await files.stat(path("b"), followSymlinks: true) }
        }
    }

    @Test func theClockIsCorrectedOnce() async throws {
        let skewed = """
            S: HTTP/1.1 403 Forbidden
            S: Date: Sun, 06 Nov 1994 08:49:37 GMT
            S: Content-Length: {length}
            S:
            S: <Error><Code>RequestTimeTooSkewed</Code></Error>

            """
        let old = ["x-amz-date: 20010909T014640Z"]
        let corrected = ["x-amz-date: 19941106T084937Z"]
        try await play([
            Exchange(Self.stat("b"), headers: old, skewed),
            Exchange(Self.stat("b"), headers: corrected, reply(listing([]))),
            Exchange(Self.stat("b"), headers: corrected, skewed), Exchange(Self.stat("b"), headers: corrected, skewed),
        ]) { files async throws in
            _ = try await files.stat(path("b"), followSymlinks: true)
            await #expect(throws: VFSError.authenticationFailed(reason: "clock skew")) {
                _ = try await files.stat(path("b"), followSymlinks: true)
            }
        }
    }

    /// The answer to a HEAD does not say why, but the one about the region does.
    @Test func theReasonOfARefusedHeadIsAskedFor() async throws {
        try await play([
            Exchange("HEAD /b/f", status(400)), Exchange("GET /b?location=", refusal(400, "ExpiredToken")),
        ]) { files async throws in
            await #expect(throws: VFSError.authenticationFailed(reason: "ExpiredToken")) {
                try await files.stat(path("b/f"), followSymlinks: true)
            }
        }
    }

    /// The time belongs to the answer that gives the reason.
    @Test func aStoreThatIsBusyWhenItIsAskedForTheReasonSaysWhen() async throws {
        let busy = refusal(503, "SlowDown").replacing("S: Content-Type", with: "S: Retry-After: 120\nS: Content-Type")
        try await play([Exchange("HEAD /b/f", status(400)), Exchange("GET /b?location=", busy)]) { files async throws in
            await #expect(throws: VFSError.serverBusy(retryAfter: 120)) {
                try await files.stat(path("b/f"), followSymlinks: true)
            }
        }
    }

    @Test func aRefusalInTheRightRegionKeepsTheRegion() async throws {
        try await play([
            Exchange(
                Self.stat("b"), headers: Self.inAmerica,
                refusal(400, "AuthorizationHeaderMalformed", "<Region>eu-1</Region>")),
            Exchange(Self.stat("b"), headers: Self.inEurope, refusal(403, "AccessDenied")),
            Exchange(Self.stat("b"), headers: Self.inEurope, reply(listing([]))),
        ]) { files async throws in
            await #expect(throws: VFSError.permissionDenied(path("b"))) {
                try await files.stat(path("b"), followSymlinks: true)
            }
            _ = try await files.stat(path("b"), followSymlinks: true)
        }
    }

    /// A store may not know its region, and a 400 can have another reason.
    @Test func aRegionThatDoesNotHelpIsForgotten() async throws {
        try await play([
            Exchange("HEAD /b/f", headers: Self.inAmerica, status(400)),
            Exchange("GET /b?location=", reply("<LocationConstraint>eu-1</LocationConstraint>")),
            Exchange("HEAD /b/f", headers: Self.inEurope, status(400)),
            Exchange(Self.stat("b"), headers: Self.inAmerica, reply(listing([]))),
        ]) { files async throws in
            await #expect(throws: VFSError.other(domain: "s3", code: 400, message: "")) {
                try await files.stat(path("b/f"), followSymlinks: true)
            }
            _ = try await files.stat(path("b"), followSymlinks: true)
        }
    }

    @Test func theClockIsCorrectedAfterAHead() async throws {
        func refused(_ date: String) -> String {
            "S: HTTP/1.1 403 Forbidden\nS: Date: \(date)\nS: Content-Length: 0\nS:\n"
        }
        try await play([
            Exchange("HEAD /b/f", headers: ["x-amz-date: 20010909T014640Z"], refused("Sun, 09 Sep 2001 02:46:40 GMT")),
            Exchange("HEAD /b/f", headers: ["x-amz-date: 20010909T024640Z"], status(200)), Self.folder("f"),
            // One minute is no reason.
            Exchange("HEAD /b/f", refused("Sun, 09 Sep 2001 02:47:40 GMT")),
        ]) { files async throws in
            #expect(try await files.stat(path("b/f"), followSymlinks: true).kind == .file)
            await #expect(throws: VFSError.permissionDenied(path("b/f"))) {
                try await files.stat(path("b/f"), followSymlinks: true)
            }
        }
    }

    // MARK: - Errors

    private static let errors: [(Int, String?, VFSError)] = [
        (404, "NoSuchKey", .notFound(.root)), (404, nil, .notFound(.root)),
        (404, "NoSuchBucket", .notFound(.root)),
        (403, "AccessDenied", .permissionDenied(.root)), (403, nil, .permissionDenied(.root)),
        (403, "InvalidAccessKeyId", .authenticationFailed(reason: "InvalidAccessKeyId")),
        (403, "SignatureDoesNotMatch", .authenticationFailed(reason: "SignatureDoesNotMatch")),
        (400, "ExpiredToken", .authenticationFailed(reason: "ExpiredToken")),
        (400, "InvalidToken", .authenticationFailed(reason: "InvalidToken")),
        (429, nil, .serverBusy()), (503, "SlowDown", .serverBusy()), (503, "ServiceUnavailable", .serverBusy()),
        (500, "InternalError", .serverBusy()), (500, nil, .serverBusy()), (400, "RequestTimeout", .timedOut),
        (400, "InvalidBucketName", .nameInvalid("")), (400, "KeyTooLongError", .nameInvalid("")),
        (405, nil, .unsupported(operation: "x")), (501, "NotImplemented", .unsupported(operation: "x")),
        (403, "QuotaExceeded", .quotaExceeded), (400, "Odd", .other(domain: "s3", code: 400, message: "Odd")),
        (507, nil, .insufficientSpace), (502, nil, .serverBusy()), (504, nil, .serverBusy()), (408, nil, .timedOut),
        (418, nil, .other(domain: "s3", code: 418, message: "")),
    ]

    /// The connection then ends as after a refused login (protocols.md section 7.2). A signature can be refused for one
    /// request alone, and access for one object.
    @Test(arguments: [
        ("ExpiredToken", true), ("InvalidToken", true), ("InvalidAccessKeyId", true), ("SignatureDoesNotMatch", false),
        ("AccessDenied", false),
    ])
    func refusedKeysEndTheLogin(code: String, ends: Bool) async throws {
        try await play([
            Exchange("GET /b/f?response-content-encoding=identity", refusal(code == "ExpiredToken" ? 400 : 403, code))
        ]) {
            files async throws in
            await #expect(throws: VFSError.self) { _ = try await files.readAll(path("b/f")) }
            let refused = Task { await files.client.loginRefusal.wait() }
            try await Task.sleep(for: .milliseconds(50))
            refused.cancel()
            #expect(await refused.value == (ends ? .authenticationFailed(reason: code) : .cancelled))
        }
    }

    @Test(arguments: errors)
    func eachRefusalHasItsError(status: Int, code: String?, expected: VFSError) {
        #expect(vfsError(S3Refusal(status: status, code: code), at: .root, "x") == expected)
    }

    @Test(arguments: [(429, nil), (500, "InternalError"), (503, nil), (503, "SlowDown")] as [(Int, String?)])
    func aBusyServerKeepsItsStatedWait(status: Int, code: String?) {
        let refusal = S3Refusal(status: status, code: code, retryAfter: 7)
        #expect(vfsError(refusal, at: .root, "x") == .serverBusy(retryAfter: 7))
    }

    @Test func anAnswerThatIsNoXMLIsAProtocolViolation() async throws {
        try await play([Exchange("GET /", reply("<html></html>"))]) { files async throws in
            await #expect(throws: VFSError.protocolViolation(detail: "S3 document of another kind")) {
                try await files.check()
            }
        }
    }

    // MARK: - Connecting

    @Test func theKeysAreAskedForAndOneRequestIsMade() async throws {
        let server = try HTTPTranscriptServer(
            name: "connect",
            text: Exchange(
                "GET /b?\(Self.query("", most: 1))", headers: ["x-amz-security-token: the token"], reply(listing([]))
            ).text)
        var configuration = configuration(port: server.port)
        configuration.bucket = "b"
        configuration.usesSessionToken = true
        let asked = Recorder<CredentialKind>()
        let files = try await S3FileSystem.connect(configuration, id: .local) { request in
            asked.append(request.kind)
            return Secret(bytes: Array((request.kind == .s3SessionToken ? "the token" : "the key").utf8))
        }
        #expect(asked.values == [.s3SecretKey, .s3SessionToken])
        try await server.finish()
        files.disconnect()
    }

    @Test func aRefusedKeyFailsTheConnection() async throws {
        let server = try HTTPTranscriptServer(
            name: "connect", text: Exchange("GET /", refusal(403, "InvalidAccessKeyId")).text)
        await #expect(throws: VFSError.authenticationFailed(reason: "InvalidAccessKeyId")) {
            _ = try await S3FileSystem.connect(configuration(port: server.port), id: .local) { _ in
                Secret(bytes: Array("wrong".utf8))
            }
        }
        try await server.finish()
    }

    // MARK: - Names

    @Test func namesAreComposed() throws {
        let files = S3FileSystem(id: .local, client: client(configuration(port: 1)))
        #expect(try files.makeName("e\u{301}").raw == Data("\u{E9}".utf8))
        for name in ["", ".", "..", "a/b", "a\0"] {
            #expect(throws: VFSError.nameInvalid(name)) { try files.makeName(name) }
        }
    }

    // MARK: - Helpers

    private static func query(_ prefix: String, most: Int = 1000, delimiter: Bool = false) -> String {
        (delimiter ? "delimiter=%2F&" : "") + "encoding-type=url&list-type=2&max-keys=\(most)&prefix=\(prefix)"
    }
}

@Suite struct Unit_S3_Address {
    private func address(
        _ endpoint: String, bucket: String = "b", key: String = "k", region: String = "us-east-1",
        usesPathStyle: Bool = false
    ) throws -> String {
        let url = try #require(URL(string: endpoint))
        var configuration = S3Configuration(endpoint: url, accessKeyID: "user")
        configuration.usesPathStyle = usesPathStyle
        let address = try S3Address(
            configuration, bucket: Data(bucket.utf8), key: Data(key.utf8), region: region)
        return "\(address.scheme)://\(address.host)\(address.path)"
    }

    @Test func theBucketIsInTheHostOrInThePath() throws {
        #expect(try address("https://s3.example") == "https://b.s3.example/k")
        #expect(try address("https://S3.example:443/", key: "") == "https://b.s3.example/")
        #expect(try address("http://s3.example:9001", usesPathStyle: true) == "http://s3.example:9001/b/k")
        #expect(try address("http://[::1]:9001", usesPathStyle: true) == "http://[::1]:9001/b/k")
        #expect(try address("https://s3.example", bucket: "", key: "") == "https://s3.example/")
    }

    /// The certificate would not cover it, and a name from a path is not always a host name.
    @Test(arguments: ["a.b", "A", "a_b"]) func aBucketThatIsNoHostNameIsInThePath(bucket: String) throws {
        #expect(try address("https://s3.example", bucket: bucket) == "https://s3.example/\(bucket)/k")
    }

    @Test func anotherRegionOfAmazonHasAnotherHost() throws {
        #expect(
            try address("https://s3.us-east-1.amazonaws.com", region: "eu-1") == "https://b.s3.eu-1.amazonaws.com/k")
        #expect(try address("https://s3.amazonaws.com", region: "eu-1") == "https://b.s3.eu-1.amazonaws.com/k")
        #expect(try address("https://s3.eu-2.amazonaws.com", region: "eu-1") == "https://b.s3.eu-1.amazonaws.com/k")
        // As it is configured.
        #expect(try address("https://s3.amazonaws.com") == "https://b.s3.amazonaws.com/k")
        #expect(try address("https://s3.eu-2.amazonaws.com") == "https://b.s3.eu-2.amazonaws.com/k")
        #expect(try address("https://a.b.amazonaws.com", region: "eu-1") == "https://b.a.b.amazonaws.com/k")
        #expect(try address("https://s3.us-east-1.example", region: "eu-1") == "https://b.s3.us-east-1.example/k")
    }

    @Test(arguments: [
        "ftp://s3.example", "https://s3.example/path", "https://s3.example?q", "https://u@s3.example", "s3",
    ])
    func anEndpointIsSchemeHostAndPort(endpoint: String) {
        #expect(throws: VFSError.unsupported(operation: "this S3 endpoint")) { try address(endpoint) }
    }
}
