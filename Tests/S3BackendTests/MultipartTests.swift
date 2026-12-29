import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

@Suite(.tags(.unit))
struct Unit_S3_PartSize {
    @Test func aPartGrowsWithTheObject() throws {
        let sizes = PartSizes()
        let mebibyte: UInt64 = 1 << 20
        let most = 625 * 1024 * mebibyte
        #expect(try sizes.part(for: nil) == 16 << 20)
        #expect(try sizes.part(for: 0) == 16 << 20)
        #expect(try sizes.part(for: 160_000 * mebibyte) == 16 << 20)
        #expect(try sizes.part(for: 160_000 * mebibyte + 1) == 17 << 20)
        #expect(try sizes.part(for: 170_000 * mebibyte) == 17 << 20)
        #expect(try sizes.part(for: most) == 64 << 20)
        for size in [most + 1, .max] {
            #expect(throws: VFSError.unsupported(operation: "object larger than 625 GiB")) {
                try sizes.part(for: size)
            }
        }
    }

    @Test func aCopyNeverNeedsTooManyParts() {
        let sizes = PartSizes()
        // Of 512 MiB they reach to 5,000 GiB.
        #expect(sizes.copyPart(for: 5_000 << 30) == 512 << 20)
        #expect(sizes.copyPart(for: 10_000 << 30) == 1 << 30)
        #expect(sizes.copyPart(for: 10_000 << 30 + 1) == 1 << 30 + 1)
    }

    @Test func theETagOfPartsIsMadeFromTheirs() {
        // By `printf 'a' | md5`, the same for `b`, and md5 of the 32 bytes.
        let parts = ["\"0cc175b9c0f1b6a831c399e269772661\"", "\"92eb5ffee6ae2fec3ad71c777531578f\""]
        #expect(multipartETag(parts) == "\"96e024ba2074fe77e8e965ba43a704be-2\"")
        #expect(multipartETag(["\"no digest\""]) == nil)
    }

    private func stored(_ sizes: [UInt64], numbers: [Int]? = nil) -> StoredParts? {
        StoredParts(
            "id",
            zip(numbers ?? Array(1...max(1, sizes.count)), sizes).map {
                UploadedPart(number: $0, etag: "e\($0)", size: $1)
            })
    }

    @Test func onlyPartsWithoutAGapAreGoneOnFrom() {
        #expect(stored([5, 5, 5])?.byteCount == 15)
        #expect(stored([5, 5, 2])?.byteCount == 12)
        #expect(stored([]) == nil)
        #expect(stored([5, 5], numbers: [2, 3]) == nil)
        #expect(stored([5, 5], numbers: [1, 3]) == nil)
        #expect(stored([5, 4, 5]) == nil)
        #expect(stored([5, 6]) == nil)
        #expect(stored([5, 0]) == nil)
        #expect(stored([64 << 20]) != nil)
        // Nobody could hold the next one in memory.
        #expect(stored([64 << 20 + 1]) == nil)
    }

    @Test func partsAreGoneOnFromOnlyIfTheObjectCanBecomeWhole() throws {
        let whole = try #require(stored([5, 5]))
        #expect(whole.canHold(nil) && whole.canHold(10) && whole.canHold(50_000))
        #expect(!whole.canHold(9) && !whole.canHold(50_001))
        // Nothing may follow a short part.
        let short = try #require(stored([5, 2]))
        #expect(short.canHold(7))
        #expect(!short.canHold(8) && !short.canHold(nil))
    }
}

/// The parts of these uploads have four bytes.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_S3_Multipart {
    private static let sizes = PartSizes(part: 4, oneCopy: 10, copyPart: 4)
    private static let file = path("b/f")
    private static let cannotResume = VFSError.unsupported(operation: "resume")

    private static let isNew = [Exchange("HEAD /b/f", status(404)), noFolder]
    private static let noFolder = Exchange(
        "GET /b?encoding-type=url&list-type=2&max-keys=1&prefix=f%2F", reply(listing([])))
    private static let created = Exchange(
        "POST /b/f?uploads=", headers: ["Content-Length: 0"],
        reply("<InitiateMultipartUploadResult><UploadId>u 1</UploadId></InitiateMultipartUploadResult>"))

    private static func part(_ number: Int, _ body: String, _ code: Int = 200) -> Exchange {
        Exchange(
            "PUT /b/f?partNumber=\(number)&uploadId=u%201", headers: ["Content-Length: \(body.count)"], body: body,
            "S: HTTP/1.1 \(code) Any\nS: Content-Length: 0\n" + (code == 200 ? "S: ETag: \"e\(number)\"\n" : "")
                + "S:\n")
    }

    private static func completed(
        _ count: Int,
        _ answer: String = "<CompleteMultipartUploadResult><ETag>\"e\"</ETag></CompleteMultipartUploadResult>"
    ) -> Exchange {
        Exchange(
            "POST /b/f?uploadId=u%201",
            body: String(decoding: completeUploadBody((1...count).map { ($0, "\"e\($0)\"") }), as: UTF8.self),
            reply(answer))
    }

    private static func uploads(_ items: (key: String, id: String, time: String)..., more: String = "") -> String {
        reply(
            "<ListMultipartUploadsResult>\(more)"
                + items.map {
                    "<Upload><Key>\($0.key)</Key><UploadId>\($0.id)</UploadId><Initiated>\($0.time)</Initiated></Upload>"
                }.joined() + "</ListMultipartUploadsResult>")
    }

    private static func listed(_ answer: String, after marker: String = "") -> Exchange {
        // Sorted by name, as the signature wants it.
        Exchange(
            "GET /b?encoding-type=url&\(marker)prefix=f&\(marker.isEmpty ? "" : "upload-id-marker=u0&")uploads=", answer
        )
    }

    private static func parts(_ sizes: Int..., from first: Int = 1, next: Int? = nil) -> String {
        reply(
            "<ListPartsResult>"
                + (next.map { "<IsTruncated>true</IsTruncated><NextPartNumberMarker>\($0)</NextPartNumberMarker>" }
                    ?? "")
                + sizes.enumerated().map {
                    "<Part><PartNumber>\(first + $0)</PartNumber><ETag>\"e\(first + $0)\"</ETag><Size>\($1)</Size></Part>"
                }.joined() + "</ListPartsResult>")
    }

    private static let early = "2026-12-29T10:00:00Z"
    private static let late = "2026-12-29T10:00:01Z"
    private static let oneUpload = listed(uploads(("f", "u 1", early)))
    private static let twoParts = Exchange("GET /b/f?uploadId=u%201", parts(4, 4))

    // MARK: - Writing

    @Test(arguments: [nil, 10] as [UInt64?])
    func aLargeObjectIsSentInParts(expectedSize: UInt64?) async throws {
        try await play(
            Self.isNew + [
                Self.created, Self.part(1, "0123"), Self.part(2, "4567"), Self.part(3, "89"),
            ] + Self.isNew + [Self.completed(3)],
            sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(
                Self.file, options: WriteOptions(mode: .create, expectedSize: expectedSize))
            for piece in ["0", "12345678", "9"] { try await sink.write(Data(piece.utf8)) }
            try await sink.finish()
        }
    }

    /// Also if its size was not known, and when it ends with a whole part.
    @Test func aSmallObjectIsOnePut() async throws {
        let put = { Exchange("PUT /b/f", headers: ["Content-Length: \($0.count)"], body: $0, status(200)) }
        try await play(
            Self.isNew + [put("0123")] + Self.isNew + [put("012")] + Self.isNew
                + [Self.created, Self.part(1, "0123")] + Self.isNew + [Self.completed(1)],
            sizes: Self.sizes
        ) { files async throws in
            for (text, expectedSize) in [("0123", 4), ("012", nil), ("0123", nil)] as [(String, UInt64?)] {
                try await files.writeFile(
                    Self.file, Data(text.utf8), options: WriteOptions(mode: .create, expectedSize: expectedSize))
            }
        }
    }

    /// Nothing but the whole parts is sent, and the upload stays.
    @Test func anAbortedWriteKeepsItsParts() async throws {
        try await play(
            Self.isNew + [
                Self.created, Self.part(1, "0123"), Self.oneUpload, Exchange("GET /b/f?uploadId=u%201", Self.parts(4)),
            ],
            sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .create, expectedSize: 10))
            try await sink.write(Data("012345".utf8))
            await sink.abort()
            #expect(try await files.resumableWriteOffset(Self.file) == 4)
        }
    }

    /// Without a part there is nothing to go on from, so the upload goes too.
    @Test func aRefusedPartFailsTheWrite() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123", 503), Self.aborted("u%201", status(204))],
            sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.serverBusy) { try await files.writeFile(Self.file, Data("0123".utf8)) }
        }
    }

    /// It is there if its ETag is the one of these parts.
    @Test(arguments: [true, false]) func anObjectIsMadeAlsoIfTheAnswerIsLost(isThere: Bool) async throws {
        let etag = isThere ? hexadecimal(Digest.of(Data([0xe1]), .md5)) + "-1" : "of the old object"
        let head = "S: HTTP/1.1 200 OK\nS: Content-Length: 0\nS: ETag: \"\(etag)\"\nS:\n"
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123")] + Self.isNew
                + [Self.completed(1, "<Error><Code>InternalError</Code></Error>"), Exchange("HEAD /b/f", head)],
            sizes: Self.sizes
        ) { files async throws in
            let write = { @Sendable in try await files.writeFile(Self.file, Data("0123".utf8)) }
            if isThere { try await write() } else { await #expect(throws: VFSError.serverBusy) { try await write() } }
        }
    }

    /// The upload can take hours. Its parts stay for the case that the other object goes.
    @Test func anObjectThatSomebodyMadeMeanwhileStays() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123"), Exchange("HEAD /b/f", status(200))], sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.alreadyExists(Self.file)) {
                try await files.writeFile(Self.file, Data("0123".utf8))
            }
        }
    }

    /// The error can also come with status 200.
    @Test func anUploadThatIsGoneAtTheEndIsTriedAgain() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123")] + Self.isNew
                + [Self.completed(1, "<Error><Code>NoSuchUpload</Code></Error>"), Exchange("HEAD /b/f", status(404))],
            sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.serverBusy) { try await files.writeFile(Self.file, Data("0123".utf8)) }
        }
    }

    /// Garage drops an upload when another one of the key completes.
    @Test func aNewUploadThatIsGoneIsTriedAgain() async throws {
        let gone = Exchange("PUT /b/f?partNumber=2&uploadId=u%201", body: "45", refusal(404, "NoSuchUpload"))
        try await play(Self.isNew + [Self.created, Self.part(1, "0123"), gone], sizes: Self.sizes) {
            files async throws in
            await #expect(throws: VFSError.serverBusy) { try await files.writeFile(Self.file, Data("012345".utf8)) }
        }
    }

    // MARK: - Going on

    @Test func aWriteGoesOnAfterItsParts() async throws {
        try await play(
            [Self.noFolder, Self.oneUpload, Self.twoParts, Self.part(3, "89"), Self.noFolder, Self.completed(3)],
            sizes: Self.sizes
        ) { files async throws in
            try await files.writeFile(
                Self.file, Data("89".utf8), options: WriteOptions(mode: .resume(at: 8), expectedSize: 10))
        }
    }

    /// Another client has aborted it, or Garage when another upload completed.
    @Test func anUploadThatIsGoneCannotGoOn() async throws {
        let gone = Exchange("PUT /b/f?partNumber=3&uploadId=u%201", body: "89", refusal(404, "NoSuchUpload"))
        try await play([Self.noFolder, Self.oneUpload, Self.twoParts, gone], sizes: Self.sizes) { files async throws in
            await #expect(throws: Self.cannotResume) {
                try await files.writeFile(
                    Self.file, Data("89".utf8), options: WriteOptions(mode: .resume(at: 8), expectedSize: 10))
            }
        }
    }

    /// The size is that of the first part, whatever the rule says now.
    @Test func thePartsKeepTheirSize() async throws {
        try await play(
            [
                Self.noFolder, Self.oneUpload, Exchange("GET /b/f?uploadId=u%201", Self.parts(3)), Self.part(2, "345"),
                Self.part(3, "6"), Self.noFolder, Self.completed(3),
            ], sizes: Self.sizes
        ) { files async throws in
            try await files.writeFile(
                Self.file, Data("3456".utf8), options: WriteOptions(mode: .resume(at: 3), expectedSize: 7))
        }
    }

    /// Every part was there, and only the end was missing.
    @Test func aWholeUploadIsOnlyCompleted() async throws {
        try await play(
            [
                Self.noFolder, Self.oneUpload, Exchange("GET /b/f?uploadId=u%201", Self.parts(4, 2)), Self.noFolder,
                Self.completed(2),
            ],
            sizes: Self.sizes
        ) { files async throws in
            try await files.writeFile(
                Self.file, Data(), options: WriteOptions(mode: .resume(at: 6), expectedSize: 6))
        }
    }

    @Test(arguments: [(7, 10), (9, 10), (8, 7)] as [(UInt64, UInt64)])
    func anotherOffsetOrSizeIsRefused(offset: UInt64, size: UInt64) async throws {
        try await play([Self.noFolder, Self.oneUpload, Self.twoParts], sizes: Self.sizes) { files async throws in
            await #expect(throws: Self.cannotResume) {
                _ = try await files.openWrite(
                    Self.file, options: WriteOptions(mode: .resume(at: offset), expectedSize: size))
            }
        }
    }

    @Test func theNewestUploadOfTheKeyCounts() async throws {
        try await play(
            [
                Self.listed(
                    Self.uploads(
                        ("f", "u0", Self.early),
                        more:
                            "<IsTruncated>true</IsTruncated><NextKeyMarker>f</NextKeyMarker><NextUploadIdMarker>u0</NextUploadIdMarker>"
                    )),
                Self.listed(
                    Self.uploads(("f", "u 1", Self.late), ("f/x", "u3", "2027-01-01T00:00:00Z")), after: "key-marker=f&"
                ),
                Exchange("GET /b/f?uploadId=u%201", Self.parts(4, next: 1)),
                // A page can be empty and not the last.
                Exchange("GET /b/f?part-number-marker=1&uploadId=u%201", Self.parts(next: 2)),
                Exchange("GET /b/f?part-number-marker=2&uploadId=u%201", Self.parts(4, 1, from: 2)),
            ], sizes: Self.sizes
        ) { files async throws in
            #expect(try await files.resumableWriteOffset(Self.file) == 9)
        }
    }

    /// No upload, two of the same second, one without parts, one that ended meanwhile, keys that may not look, and stores
    /// without such a list.
    @Test func thereCanBeNothingToGoOnFrom() async throws {
        let parts = { Exchange("GET /b/f?uploadId=u%201", $0) }
        try await play(
            [
                Self.listed(Self.uploads()), Self.listed(Self.uploads(("f", "u 1", Self.late), ("f", "u2", Self.late))),
                Self.oneUpload, parts(Self.parts()), Self.oneUpload, parts(refusal(404, "NoSuchUpload")),
                Self.listed(refusal(403, "AccessDenied")), Self.oneUpload, parts(refusal(403, "AccessDenied")),
                Self.listed(refusal(400, "NotImplemented")), Self.listed(reply(listing([]))),
            ], sizes: Self.sizes
        ) { files async throws in
            for _ in 1...8 { #expect(try await files.resumableWriteOffset(Self.file) == nil) }
            #expect(try await files.resumableWriteOffset(path("b")) == nil)
        }
    }

    /// The parts are not to be forgotten because the keys have ended.
    @Test func keysThatAreRefusedDoNotMeanThatThereIsNothing() async throws {
        try await play([Self.listed(refusal(403, "ExpiredToken"))], sizes: Self.sizes) { files async throws in
            await #expect(throws: VFSError.authenticationFailed(reason: "ExpiredToken")) {
                _ = try await files.resumableWriteOffset(Self.file)
            }
        }
    }

    // MARK: - Starting over

    private static func aborted(_ id: String, _ answer: String) -> Exchange {
        Exchange("DELETE /b/f?uploadId=\(id)", answer)
    }

    /// The engine drops an upload in this way (protocols.md section 7.4). The object is not touched.
    @Test func startingOverAbortsTheUpload() async throws {
        try await play(
            [
                Self.oneUpload, Self.twoParts, Self.aborted("u%201", status(204)), Self.noFolder,
                // Nobody can tell which is the newest, so the engine has not asked about them.
                Self.listed(Self.uploads(("f", "u 1", Self.late), ("f", "u2", Self.late), ("f", "u3", Self.early))),
                Self.noFolder,
                // It is gone already.
                Self.oneUpload, Self.twoParts, Self.aborted("u%201", refusal(404, "NoSuchUpload")), Self.noFolder,
                // It is not known to be ours.
                Self.oneUpload, Exchange("GET /b/f?uploadId=u%201", Self.parts()), Self.noFolder,
                // These keys may not abort, but they may write.
                Self.oneUpload, Self.twoParts, Self.aborted("u%201", refusal(403, "AccessDenied")), Self.noFolder,
            ], sizes: Self.sizes
        ) { files async throws in
            for _ in 1...5 {
                let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .truncate))
                await sink.abort()
            }
        }
    }

    /// Somebody has made a folder of its name.
    @Test func theUploadGoesAlsoIfTheObjectCannotBeMade() async throws {
        try await play(
            [
                Self.oneUpload, Self.twoParts, Self.aborted("u%201", status(204)),
                Exchange("GET /b?encoding-type=url&list-type=2&max-keys=1&prefix=f%2F", reply(listing(["f/x"]))),
            ], sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.file)) {
                _ = try await files.openWrite(Self.file, options: WriteOptions(mode: .truncate))
            }
        }
    }

    // MARK: - Large copies

    private static let head = Exchange(
        "HEAD /b/s",
        "S: HTTP/1.1 200 OK\nS: Content-Length: 11\nS: ETag: \"v1\"\nS: Content-Type: text/x\nS: X-Amz-Meta-A: 1\nS:\n")
    private static func tags(_ answer: String) -> Exchange { Exchange("GET /b/s?tagging=", answer) }
    private static let noTags = tags(reply("<Tagging><TagSet/></Tagging>"))
    private static func createdCopy(_ headers: String...) -> Exchange {
        Exchange(
            "POST /b/f?uploads=", headers: ["content-type: text/x", "x-amz-meta-a: 1"] + headers,
            reply("<InitiateMultipartUploadResult><UploadId>u 1</UploadId></InitiateMultipartUploadResult>"))
    }

    private static func copied(_ number: Int, _ range: String, _ answer: String? = nil) -> Exchange {
        Exchange(
            "PUT /b/f?partNumber=\(number)&uploadId=u%201",
            headers: [
                "x-amz-copy-source: /b/s", "x-amz-copy-source-range: bytes=\(range)",
                "x-amz-copy-source-if-match: \"v1\"",
            ], answer ?? reply("<CopyPartResult><ETag>\"e\(number)\"</ETag></CopyPartResult>"))
    }

    /// CopyObject keeps them, and a move removes the source.
    @Test func aLargeCopyKeepsTheTags() async throws {
        let tagged = Self.tags(
            reply(
                "<Tagging><TagSet><Tag><Key>keep it</Key><Value>a&amp;b</Value></Tag><Tag><Key>x</Key><Value/></Tag></TagSet></Tagging>"
            ))
        try await play(
            [
                Self.head, tagged, Self.createdCopy("x-amz-tagging: keep%20it=a%26b&x="), Self.copied(1, "0-3"),
                Self.copied(2, "4-7"), Self.copied(3, "8-10"), Exchange("HEAD /b/f", status(404)), Self.noFolder,
                Self.completed(3),
            ], sizes: Self.sizes
        ) { files async throws in
            try await files.copyWithinFileSystem(path("b/s"), to: Self.file, progress: nil)
        }
    }

    /// Nobody would hear that they are lost.
    @Test func tagsThatMayNotBeReadFailALargeCopy() async throws {
        try await play([Self.head, Self.tags(refusal(403, "AccessDenied"))], sizes: Self.sizes) { files async throws in
            await #expect(throws: VFSError.permissionDenied(path("b/s"))) {
                try await files.copyWithinFileSystem(path("b/s"), to: Self.file, progress: nil)
            }
        }
    }

    @Test func aLargeObjectIsCopiedInRanges() async throws {
        let done = Recorder<UInt64>()
        try await play(
            [
                Self.head, Self.tags(refusal(501, "NotImplemented")), Self.createdCopy(), Self.copied(1, "0-3"),
                Self.copied(2, "4-7"), Self.copied(3, "8-10"),
                Exchange("HEAD /b/f", status(404)), Self.noFolder, Self.completed(3),
            ], sizes: Self.sizes
        ) { files async throws in
            try await files.copyWithinFileSystem(path("b/s"), to: Self.file) { done.append($0) }
        }
        #expect(done.values == [4, 8, 11])
    }

    /// The copy can take hours, and the source would be removed after it.
    @Test func aLargeCopyDoesNotReplaceWhatSomebodyMadeMeanwhile() async throws {
        try await play(
            Self.isNew + [
                Self.head, Self.noTags, Self.createdCopy(), Self.copied(1, "0-3"), Self.copied(2, "4-7"),
                Self.copied(3, "8-10"),
                Exchange("HEAD /b/f", status(200)), Self.aborted("u%201", status(204)),
            ], sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.alreadyExists(Self.file)) {
                try await files.rename(path("b/s"), to: Self.file, overwrite: false)
            }
        }
    }

    @Test func aFailedLargeCopyLeavesNoParts() async throws {
        try await play(
            [
                Self.head, Self.noTags, Self.createdCopy(), Self.copied(1, "0-3"),
                Self.copied(2, "4-7", refusal(412, "PreconditionFailed")),
                Exchange("DELETE /b/f?uploadId=u%201", status(204)),
            ], sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.other(domain: "s3", code: 412, message: "PreconditionFailed")) {
                try await files.copyWithinFileSystem(path("b/s"), to: Self.file, progress: nil)
            }
        }
    }
}
