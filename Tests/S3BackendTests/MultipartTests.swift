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

    private static func parts(_ sizes: Int..., from first: Int = 1, next: Int? = nil) -> String {
        reply(
            "<ListPartsResult>"
                + (next.map { "<IsTruncated>true</IsTruncated><NextPartNumberMarker>\($0)</NextPartNumberMarker>" }
                    ?? "")
                + sizes.enumerated().map {
                    "<Part><PartNumber>\(first + $0)</PartNumber><ETag>\"e\(first + $0)\"</ETag><Size>\($1)</Size></Part>"
                }.joined() + "</ListPartsResult>")
    }

    /// ListParts of the upload with this id, as it is written in the query.
    private static func listed(_ answer: String, _ id: String = "u%201") -> Exchange {
        Exchange("GET /b/f?uploadId=\(id)", answer)
    }

    private static let twoParts = listed(parts(4, 4))

    private static func resume(at offset: UInt64, of size: UInt64, _ id: String? = "u 1") -> WriteOptions {
        WriteOptions(mode: .resume(at: offset), expectedSize: size, uploadID: id)
    }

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

    /// So that the caller can save the id before the first byte is sent. Nothing is stored yet, so abort takes it along.
    @Test func theUploadIsThereAsSoonAsTheSizeCallsForOne() async throws {
        // The abort does not wait, so it comes last.
        try await play(
            Self.isNew + Self.isNew + [Self.created, Self.aborted("u%201", status(204))], sizes: Self.sizes
        ) { files async throws in
            // One part is one PutObject.
            let small = try await files.openWrite(Self.file, options: WriteOptions(mode: .create, expectedSize: 4))
            #expect(await small.uploadID == nil)
            await small.abort()
            let large = try await files.openWrite(Self.file, options: WriteOptions(mode: .create, expectedSize: 5))
            #expect(await large.uploadID == "u 1")
            await large.abort()
            #expect(await large.uploadID == nil)
        }
    }

    @Test func anUploadOfUnknownSizeBeginsWithItsFirstPart() async throws {
        try await play(Self.isNew + [Self.created, Self.part(1, "0123")], sizes: Self.sizes) { files async throws in
            let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .create))
            #expect(await sink.uploadID == nil)
            try await sink.write(Data("012".utf8))
            #expect(await sink.uploadID == nil)
            try await sink.write(Data("3".utf8))
            #expect(await sink.uploadID == "u 1")
            await sink.abort()
            #expect(await sink.uploadID == "u 1")
        }
    }

    /// The content can be shorter than it was said to be. An upload cannot be completed without a part.
    @Test func aWriteThatEndsBeforeItsFirstPartIsStillMade() async throws {
        let empty = Exchange("PUT /b/f", headers: ["Content-Length: 0"], status(200))
        try await play(
            Self.isNew + [Self.created, Self.part(1, "01")] + Self.isNew + [Self.completed(1)] + Self.isNew
                + [Self.created, empty, Self.aborted("u%201", status(204))],
            sizes: Self.sizes
        ) { files async throws in
            for text in ["01", ""] {
                try await files.writeFile(
                    Self.file, Data(text.utf8), options: WriteOptions(mode: .create, expectedSize: 10))
            }
        }
    }

    /// Nothing but the whole parts is sent, and the upload stays.
    @Test func anAbortedWriteKeepsItsParts() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123"), Self.listed(Self.parts(4))], sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .create, expectedSize: 10))
            try await sink.write(Data("012345".utf8))
            await sink.abort()
            let id = try #require(await sink.uploadID)
            #expect(try await files.resumableWriteOffset(Self.file, uploadID: id) == 4)
        }
    }

    /// Without a part there is nothing to go on from, so the upload goes too.
    @Test func aRefusedPartFailsTheWrite() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123", 503), Self.aborted("u%201", status(204))],
            sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .create))
            await #expect(throws: VFSError.serverBusy()) { try await sink.write(Data("0123".utf8)) }
            await sink.abort()
            #expect(await sink.uploadID == nil)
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
            if isThere { try await write() } else { await #expect(throws: VFSError.serverBusy()) { try await write() } }
        }
    }

    /// The upload can take hours. Its parts stay for the case that the other object goes.
    @Test func anObjectThatSomebodyMadeMeanwhileStays() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123"), Exchange("HEAD /b/f", status(200))], sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: .create))
            try await sink.write(Data("0123".utf8))
            await #expect(throws: VFSError.alreadyExists(Self.file)) { try await sink.finish() }
            await sink.abort()
            #expect(await sink.uploadID == "u 1")
        }
    }

    /// The error can also come with status 200.
    @Test func anUploadThatIsGoneAtTheEndIsTriedAgain() async throws {
        try await play(
            Self.isNew + [Self.created, Self.part(1, "0123")] + Self.isNew
                + [Self.completed(1, "<Error><Code>NoSuchUpload</Code></Error>"), Exchange("HEAD /b/f", status(404))],
            sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await files.writeFile(Self.file, Data("0123".utf8)) }
        }
    }

    /// Garage drops an upload when another one of the key completes.
    @Test func aNewUploadThatIsGoneIsTriedAgain() async throws {
        let gone = Exchange("PUT /b/f?partNumber=2&uploadId=u%201", body: "45", refusal(404, "NoSuchUpload"))
        try await play(Self.isNew + [Self.created, Self.part(1, "0123"), gone], sizes: Self.sizes) {
            files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await files.writeFile(Self.file, Data("012345".utf8)) }
        }
    }

    // MARK: - Going on

    @Test func aWriteGoesOnAfterItsParts() async throws {
        try await play(
            [Self.noFolder, Self.twoParts, Self.part(3, "89"), Self.noFolder, Self.completed(3)], sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(Self.file, options: Self.resume(at: 8, of: 10))
            #expect(await sink.uploadID == "u 1")
            try await sink.write(Data("89".utf8))
            try await sink.finish()
        }
    }

    /// "u2" is another upload of the key, and the newer one. No list of the uploads is asked for, so it cannot count.
    @Test func theGivenUploadCounts() async throws {
        try await play(
            [
                Self.twoParts, Self.listed(Self.parts(4), "u2"), Self.noFolder, Self.twoParts, Self.part(3, "89"),
                Self.noFolder, Self.completed(3),
            ], sizes: Self.sizes
        ) { files async throws in
            #expect(try await files.resumableWriteOffset(Self.file, uploadID: "u 1") == 8)
            #expect(try await files.resumableWriteOffset(Self.file, uploadID: "u2") == 4)
            try await files.writeFile(Self.file, Data("89".utf8), options: Self.resume(at: 8, of: 10))
        }
    }

    /// Another client has aborted it, or Garage when another upload completed.
    @Test func anUploadThatIsGoneCannotGoOn() async throws {
        let gone = Exchange("PUT /b/f?partNumber=3&uploadId=u%201", body: "89", refusal(404, "NoSuchUpload"))
        try await play([Self.noFolder, Self.twoParts, gone], sizes: Self.sizes) { files async throws in
            await #expect(throws: Self.cannotResume) {
                try await files.writeFile(Self.file, Data("89".utf8), options: Self.resume(at: 8, of: 10))
            }
        }
    }

    /// Nothing is made and nothing is aborted.
    @Test func anUploadThatTheServerDoesNotKnowCannotGoOn() async throws {
        let unknown = Self.listed(refusal(404, "NoSuchUpload"), "u2")
        try await play([unknown, Self.noFolder, unknown], sizes: Self.sizes) { files async throws in
            #expect(try await files.resumableWriteOffset(Self.file, uploadID: "u2") == nil)
            await #expect(throws: Self.cannotResume) {
                _ = try await files.openWrite(Self.file, options: Self.resume(at: 8, of: 10, "u2"))
            }
        }
    }

    /// Which upload is the caller's own cannot be told.
    @Test func withoutAnIdNothingGoesOn() async throws {
        try await play([], sizes: Self.sizes) { files async throws in
            await #expect(throws: Self.cannotResume) {
                _ = try await files.openWrite(Self.file, options: Self.resume(at: 8, of: 10, nil))
            }
        }
    }

    /// The size is that of the first part, whatever the rule says now.
    @Test func thePartsKeepTheirSize() async throws {
        try await play(
            [
                Self.noFolder, Self.listed(Self.parts(3)), Self.part(2, "345"), Self.part(3, "6"), Self.noFolder,
                Self.completed(3),
            ], sizes: Self.sizes
        ) { files async throws in
            try await files.writeFile(Self.file, Data("3456".utf8), options: Self.resume(at: 3, of: 7))
        }
    }

    /// Every part was there, and only the end was missing.
    @Test func aWholeUploadIsOnlyCompleted() async throws {
        try await play(
            [Self.noFolder, Self.listed(Self.parts(4, 2)), Self.noFolder, Self.completed(2)], sizes: Self.sizes
        ) { files async throws in
            try await files.writeFile(Self.file, Data(), options: Self.resume(at: 6, of: 6))
        }
    }

    /// No part is sent, the upload is not completed and it stays.
    @Test(arguments: [(7, 10), (9, 10), (8, 7)] as [(UInt64, UInt64)])
    func anotherOffsetOrSizeIsRefused(offset: UInt64, size: UInt64) async throws {
        try await play([Self.noFolder, Self.twoParts], sizes: Self.sizes) { files async throws in
            await #expect(throws: Self.cannotResume) {
                _ = try await files.openWrite(Self.file, options: Self.resume(at: offset, of: size))
            }
        }
    }

    @Test func everyPageOfThePartsIsRead() async throws {
        try await play(
            [
                Self.listed(Self.parts(4, next: 1)),
                // A page can be empty and not the last.
                Exchange("GET /b/f?part-number-marker=1&uploadId=u%201", Self.parts(next: 2)),
                Exchange("GET /b/f?part-number-marker=2&uploadId=u%201", Self.parts(4, 1, from: 2)),
            ], sizes: Self.sizes
        ) { files async throws in
            #expect(try await files.resumableWriteOffset(Self.file, uploadID: "u 1") == 9)
        }
    }

    /// No parts, an upload that ended meanwhile, keys that may not look, and stores without such a list.
    @Test func thereCanBeNothingToGoOnFrom() async throws {
        try await play(
            [
                Self.listed(Self.parts()), Self.listed(refusal(404, "NoSuchUpload")),
                Self.listed(refusal(403, "AccessDenied")), Self.listed(refusal(400, "NotImplemented")),
                Self.listed(reply(listing([]))),
            ], sizes: Self.sizes
        ) { files async throws in
            for _ in 1...5 { #expect(try await files.resumableWriteOffset(Self.file, uploadID: "u 1") == nil) }
            for noObject in [VFSPath.root, path("b")] {
                #expect(try await files.resumableWriteOffset(noObject, uploadID: "u 1") == nil)
            }
        }
    }

    /// The parts are not to be forgotten because the keys have ended.
    @Test func keysThatAreRefusedDoNotMeanThatThereIsNothing() async throws {
        let refused = refusal(403, "ExpiredToken")
        try await play([Self.listed(refused), Self.aborted("u%201", refused)], sizes: Self.sizes) {
            files async throws in
            let error = VFSError.authenticationFailed(reason: "ExpiredToken")
            await #expect(throws: error) {
                _ = try await files.resumableWriteOffset(Self.file, uploadID: "u 1")
            }
            await #expect(throws: error) {
                _ = try await files.openWrite(Self.file, options: WriteOptions(mode: .truncate, uploadID: "u 1"))
            }
        }
    }

    // MARK: - Starting over

    private static func aborted(_ id: String, _ answer: String) -> Exchange {
        Exchange("DELETE /b/f?uploadId=\(id)", answer)
    }

    /// The engine drops an upload in this way (protocols.md section 7.4). The object is not touched, and no upload is
    /// aborted but the one that is named.
    @Test func startingOverAbortsTheNamedUpload() async throws {
        try await play(
            [
                Self.aborted("u%201", status(204)), Self.noFolder,
                // It is gone already.
                Self.aborted("u%201", refusal(404, "NoSuchUpload")), Self.noFolder,
                // These keys may not abort, but they may write.
                Self.aborted("u%201", refusal(403, "AccessDenied")), Self.noFolder,
                // None is named.
                Self.noFolder,
            ] + Self.isNew, sizes: Self.sizes
        ) { files async throws in
            let options =
                [
                    (.truncate, "u 1"), (.truncate, "u 1"), (.truncate, "u 1"), (.truncate, nil), (.create, "u 1"),
                ] as [(WriteOptions.Mode, String?)]
            for (mode, id) in options {
                let sink = try await files.openWrite(Self.file, options: WriteOptions(mode: mode, uploadID: id))
                await sink.abort()
            }
        }
    }

    /// The old upload goes before the new one is made.
    @Test func startingOverALargeObjectMakesAnotherUpload() async throws {
        try await play(
            [Self.aborted("u2", status(204)), Self.noFolder, Self.created, Self.aborted("u%201", status(204))],
            sizes: Self.sizes
        ) { files async throws in
            let sink = try await files.openWrite(
                Self.file, options: WriteOptions(mode: .truncate, expectedSize: 10, uploadID: "u2"))
            #expect(await sink.uploadID == "u 1")
            await sink.abort()
        }
    }

    /// Somebody has made a folder of its name.
    @Test func theUploadGoesAlsoIfTheObjectCannotBeMade() async throws {
        try await play(
            [
                Self.aborted("u%201", status(204)),
                Exchange("GET /b?encoding-type=url&list-type=2&max-keys=1&prefix=f%2F", reply(listing(["f/x"]))),
            ], sizes: Self.sizes
        ) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.file)) {
                _ = try await files.openWrite(Self.file, options: WriteOptions(mode: .truncate, uploadID: "u 1"))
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
        let noSourceFolder = Exchange(
            "GET /b?encoding-type=url&list-type=2&max-keys=1&prefix=s%2F", reply(listing([])))
        try await play(
            Self.isNew + [
                noSourceFolder, Self.head, Self.noTags, Self.createdCopy(), Self.copied(1, "0-3"),
                Self.copied(2, "4-7"),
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
