import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// The requests of each operation of protocols.md section 8.3, against scripted answers.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_WebDAV_Operations {
    private static let f = path("f")
    private static let d = path("d")

    // MARK: - Reading

    @Test func aListingAsksForFiveProperties() async throws {
        let body = """
            <?xml version="1.0" encoding="utf-8"?>
            C: <propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/><getlastmodified/><creationdate/>\
            <getetag/></prop></propfind>
            """
        try await play([
            Exchange(
                "PROPFIND /dav/a%20%2B%C3%A9/", ["Depth: 1"], body: body,
                multistatus(folder("/dav/a%20+%C3%A9/"), file("/dav/a%20+%C3%A9/x", size: 7), folder("/dav/a%20+é/y/")))
        ]) { files async throws in
            let entries = try await files.entries(path("a +é"))
            #expect(entries.map(\.name.display) == ["x", "y"])
            #expect(entries.map(\.kind) == [.file, .directory])
            #expect(entries[0].size == 7)
        }
    }

    @Test func aListingOfAFileFails() async throws {
        for answer in [
            [Self.listing("f", multistatus(file("/dav/f")))], [Self.listing("f", status(404)), Self.isFile("f")],
        ] {
            try await play(answer) { files async throws in
                await #expect(throws: VFSError.notADirectory(Self.f)) { try await files.entries(Self.f) }
            }
        }
        try await play([Self.listing("f", status(404)), Self.none("f")]) { files async throws in
            await #expect(throws: VFSError.notFound(Self.f)) { try await files.entries(Self.f) }
        }
    }

    @Test func statOfAFileAndOfTheRoot() async throws {
        try await play([
            look("/dav/f", multistatus(file("/dav/f", size: 3))), look("/dav/", multistatus(folder("/dav/"))),
        ]) { files async throws in
            let entry = try await files.stat(Self.f, followSymlinks: true)
            #expect(entry.name.display == "f")
            #expect(entry.size == 3)
            #expect(try await files.stat(.root, followSymlinks: true).kind == .directory)
        }
    }

    /// Apache redirects to the folder.
    @Test func statOfAFolderAddsTheSlash() async throws {
        try await play([
            look("/dav/d", status(301, "Location: /dav/d/")), look("/dav/d/", multistatus(folder("/dav/d/"))),
        ]) { files async throws in
            #expect(try await files.stat(Self.d, followSymlinks: true).kind == .directory)
        }
    }

    /// The status can stand in place of the properties.
    @Test func aMissingFileInsideAMultistatus() async throws {
        try await play([look("/dav/f", multistatus(failed("/dav/f", "404 Not Found")))]) { files async throws in
            await #expect(throws: VFSError.notFound(Self.f)) { try await files.stat(Self.f, followSymlinks: true) }
        }
        try await play([look("/dav/f", multistatus(failed("/dav/f", "403 Forbidden")))]) { files async throws in
            await #expect(throws: VFSError.permissionDenied(Self.f)) {
                try await files.stat(Self.f, followSymlinks: true)
            }
        }
    }

    /// Only below the root an empty `200` is an answer of `x/net/webdav`. Else it is one of a web server.
    @Test func aServerWithoutPROPFINDIsNotOneWithoutPermission() async throws {
        for (target, answer) in [("", status(200)), ("f", Self.bytes("hello"))] {
            try await play([look("/dav/\(target)", answer)]) { files async throws in
                await #expect(throws: VFSError.unsupported(operation: "PROPFIND")) {
                    try await files.stat(path(target), followSymlinks: true)
                }
            }
        }
    }

    @Test func aReadAsksForARangeOnlyAfterTheStart() async throws {
        let part = "S: HTTP/1.1 206 Part\nS: Content-Range: bytes 2-6/7\nS: Content-Length: {length}\nS:\nS: llo\n"
        try await play([
            Self.isFile("f"), Exchange("GET /dav/f", Self.bytes("hello")), Self.isFile("f"),
            Exchange("GET /dav/f", ["Range: bytes=2*"], part),
            Self.isFile("f"), Exchange("GET /dav/f", ["Range: bytes=7*"], status(416)),
        ]) { files async throws in
            #expect(try await files.readAll(Self.f) == Data("hello\r\n".utf8))
            #expect(try await read(files, 2) == "llo\r\n")
            #expect(try await read(files, 7) == "")
        }
    }

    @Test func aServerThatIgnoresTheRangeCannotResume() async throws {
        try await play([Self.isFile("f"), Exchange("GET /dav/f", Self.bytes("hello"))]) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "resume")) { try await read(files, 2) }
        }
        // On Linux the transport itself looks, and asks again without a range.
        #if canImport(Darwin)
            let other =
                "S: HTTP/1.1 206 Part\nS: Content-Range: bytes 0-6/7\nS: Content-Length: {length}\nS:\nS: hello\n"
            try await play([Self.isFile("f"), Exchange("GET /dav/f", other)]) { files async throws in
                await #expect(throws: VFSError.self) { try await read(files, 2) }
            }
        #endif
    }

    /// `URLSession` would decode it (protocols.md section 8.6).
    @Test(arguments: ["gzip", "x-gzip", "br"]) func aCodedFileIsRefused(coding: String) async throws {
        let refused = VFSError.unsupported(operation: "read file with a content encoding")
        try await play([
            Self.isFile("f"), Exchange("GET /dav/f", Self.bytes("hello", "S: Content-Encoding: \(coding)\n")),
        ]) {
            files async throws in
            await #expect(throws: refused) { try await files.readAll(Self.f) }
        }
        let part =
            "S: HTTP/1.1 206 Part\nS: Content-Encoding: \(coding)\nS: Content-Range: bytes 2-6/7\n"
            + "S: Content-Length: {length}\nS:\nS: llo\n"
        try await play([Self.isFile("f"), Exchange("GET /dav/f", part)]) { files async throws in
            await #expect(throws: refused) { try await read(files, 2) }
        }
    }

    /// Many servers answer the GET with a page about it.
    @Test func aFolderCannotBeRead() async throws {
        try await play([look("/dav/d", multistatus(folder("/dav/d"))), Self.none("f")]) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.d)) { try await files.readAll(Self.d) }
            await #expect(throws: VFSError.notFound(Self.f)) { try await files.readAll(Self.f) }
        }
    }

    /// SFTPGo would take `a\b` for the file `b` in the folder `a`. The one request looks at the source of a `MOVE` or `COPY`.
    @Test func aBackslashIsNeverSentToSFTPGo() async throws {
        let refused = VFSError.nameInvalid("a\\b")
        for bad in [path("a\\b"), path("a\\b/c")] {
            try await play([], refusesBackslash: true) { files async throws in
                await #expect(throws: refused) { try await files.entries(bad) }
                await #expect(throws: refused) { try await files.stat(bad, followSymlinks: true) }
                await #expect(throws: refused) { try await files.openRead(bad, offset: 0) }
                await #expect(throws: refused) { try await files.openWrite(bad, options: WriteOptions(mode: .create)) }
                await #expect(throws: refused) { try await files.createDirectory(bad) }
                await #expect(throws: refused) { try await files.remove(bad) }
                await #expect(throws: refused) { try await files.freeSpace(at: bad) }
                await #expect(throws: refused) { try await files.rename(bad, to: Self.f, overwrite: false) }
                await #expect(throws: refused) { try await files.copyWithinFileSystem(bad, to: Self.f, progress: nil) }
            }
            try await play([Self.isFile("f"), Self.isFile("f"), Self.isFile("f")], refusesBackslash: true) {
                files async throws in
                for overwrite in [false, true] {
                    await #expect(throws: refused) { try await files.rename(Self.f, to: bad, overwrite: overwrite) }
                }
                await #expect(throws: refused) { try await files.copyWithinFileSystem(Self.f, to: bad, progress: nil) }
            }
        }
        try await play([], refusesBackslash: true) { files async throws in
            #expect(throws: refused) { try files.makeName("a\\b") }
        }
        // The other servers keep it.
        try await play([look("/dav/a%5Cb", multistatus(file("/dav/a%5Cb")))]) { files async throws in
            #expect(try await files.stat(path("a\\b"), followSymlinks: true).name.display == "a\\b")
        }
    }

    // MARK: - Writing

    /// nginx says `500` if the folder is missing.
    @Test func aFailedPutLooksForTheFolder() async throws {
        let missing = path("d/f")
        let put = [Self.none("d/f"), Exchange("PUT /dav/d/f", status(500))]
        try await play(put + [Self.none("d")]) { files async throws in
            await #expect(throws: VFSError.notFound(missing)) { try await files.writeFile(missing, Data()) }
        }
        let error = VFSError.other(domain: "webdav", code: 500, message: "HTTP 500")
        for answer in [multistatus(folder("/dav/d")), status(500)] {
            try await play(put + [look("/dav/d", answer), Self.none("d/f")]) { files async throws in
                await #expect(throws: error) { try await files.writeFile(missing, Data()) }
            }
        }
    }

    @Test func aNewFileIsPutOnlyIfThereIsNone() async throws {
        try await play([
            Self.none("f"),
            Exchange("PUT /dav/f", ["If-None-Match: *", "Content-Length: 5", "no Expect"], body: "hello", status(201)),
            Self.none("f"), Exchange("PUT /dav/f", ["Content-Length: 0"], status(201)),
        ]) { files async throws in
            try await files.writeFile(Self.f, Data("hello".utf8), options: WriteOptions(mode: .create, expectedSize: 5))
            try await files.writeFile(Self.f, Data(), options: WriteOptions(mode: .create, expectedSize: 0))
        }
    }

    @Test func aFileIsReplacedOnlyWhenAsked() async throws {
        try await play([
            Self.isFile("f"), Self.isFile("f"),
            Exchange("PUT /dav/f", ["no If-None-Match"], body: "hello", status(204)),
        ]) { files async throws in
            await #expect(throws: VFSError.alreadyExists(Self.f)) { try await files.writeFile(Self.f, Data()) }
            try await files.writeFile(Self.f, Data("hello".utf8), options: WriteOptions(mode: .truncate))
        }
        try await play([Self.none("f"), Exchange("PUT /dav/f", status(412))]) { files async throws in
            await #expect(throws: VFSError.alreadyExists(Self.f)) { try await files.writeFile(Self.f, Data()) }
        }
        try await play([look("/dav/d", multistatus(folder("/dav/d")))]) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.d)) {
                try await files.writeFile(Self.d, Data(), options: WriteOptions(mode: .truncate))
            }
        }
        try await play([]) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "resume")) {
                _ = try await files.openWrite(Self.f, options: WriteOptions(mode: .resume(at: 1)))
            }
        }
    }

    /// A server that would refuse it does so before the content is sent.
    @Test func aLargeFileAsksFirst() async throws {
        let size = 1 << 20
        try await play([
            Self.none("f"),
            Exchange(
                "PUT /dav/f", ["Expect: 100-continue", "Content-Length: \(size)"], "C: {bytes 0}\n" + status(403)),
        ]) { files async throws in
            await #expect(throws: VFSError.permissionDenied(Self.f)) {
                try await files.writeFile(
                    Self.f, Data(count: size), options: WriteOptions(mode: .create, expectedSize: UInt64(size)))
            }
        }
    }

    /// It says why, and what it may have made of the file goes.
    @Test func aServerThatRefusesDuringTheUpload() async throws {
        try await play([
            Self.none("f"), Exchange("PUT /dav/f", status(413, "Connection: close") + "S: close\n"),
            look("/dav/f", multistatus(file("/dav/f", size: 0))), Exchange("DELETE /dav/f", status(204)),
        ]) { files async throws in
            await #expect(throws: VFSError.other(domain: "webdav", code: 413, message: "HTTP 413")) {
                try await files.writeFile(
                    Self.f, Data(count: 100), options: WriteOptions(mode: .create, expectedSize: 100))
            }
        }
    }

    /// The error of the request, not that its reader was stopped.
    @Test func aRefusalWhileTheSourceIsSlow() async throws {
        // The transport sends pieces of 16 KiB and holds the last one.
        let refused = Exchange(
            "PUT /dav/f", ["Content-Length: 500000"],
            "C: {bytes 98304}\n" + status(507, "Connection: close") + "S: close\n")
        try await play([Self.isFile("f"), refused]) { files async throws in
            let sink = try await files.openWrite(Self.f, options: WriteOptions(mode: .truncate, expectedSize: 500_000))
            try await sink.write(Data(count: 100_000))
            try await Task.sleep(for: .milliseconds(300))
            await #expect(throws: VFSError.insufficientSpace) { try await sink.write(Data(count: 100_000)) }
            await sink.abort()
        }
    }

    /// What is there now is of somebody else.
    @Test(arguments: [403, 409, 412, 423, 429]) func aRefusedUploadRemovesNothing(code: Int) async throws {
        try await play([Self.none("f"), Exchange("PUT /dav/f", status(code))]) { files async throws in
            await #expect(throws: VFSError.self) { try await files.writeFile(Self.f, Data()) }
        }
    }

    @Test func anAbortedNewFileIsRemoved() async throws {
        let upload = Exchange(
            "PUT /dav/f", ["Content-Length: 500000"], "C: {bytes 100000}\nS: HTTP/1.1 100 Continue\nS:\nC: close\n")
        let part = look("/dav/f", multistatus(file("/dav/f", size: 100_000)))
        // What another client has put there meanwhile, on a server that shows an upload only when it is complete.
        let other = look("/dav/f", multistatus(file("/dav/f", size: 500_000)))
        let unknown = look("/dav/f", multistatus(folder("/dav/f").replacing("<D:collection/>", with: "")))
        let made = look("/dav/f", multistatus(folder("/dav/f/")))
        for remains in [
            [part, Exchange("DELETE /dav/f", status(204))],
            [part, Exchange("DELETE /dav/f", status(423)), part, Exchange("DELETE /dav/f", status(204))],
            [part, Exchange("DELETE /dav/f", status(403))], [other], [unknown], [made], [Self.none("f")],
        ] {
            try await play([Self.none("f"), upload] + remains) { files async throws in
                let sink = try await files.openWrite(
                    Self.f, options: WriteOptions(mode: .create, expectedSize: 500_000))
                try await sink.write(Data(count: 400_000))
                await sink.abort()
            }
        }
        // The old file can still be there.
        try await play([Self.isFile("f"), upload]) { files async throws in
            let sink = try await files.openWrite(Self.f, options: WriteOptions(mode: .truncate, expectedSize: 500_000))
            try await sink.write(Data(count: 400_000))
            await sink.abort()
        }
    }

    @Test func aFolderIsMadeOnce() async throws {
        let make = "MKCOL /dav/d/"
        try await play([Self.none("d"), Exchange(make, status(201))]) { files async throws in
            try await files.createDirectory(Self.d)
        }
        try await play([look("/dav/d", multistatus(folder("/dav/d/")))]) { files async throws in
            await #expect(throws: VFSError.alreadyExists(Self.d)) { try await files.createDirectory(Self.d) }
        }
        for (code, error) in [(405, VFSError.alreadyExists(Self.d)), (409, .notFound(Self.d))] {
            try await play([Self.none("d"), Exchange(make, status(code))]) { files async throws in
                await #expect(throws: error) { try await files.createDirectory(Self.d) }
            }
        }
    }

    // MARK: - Rename and copy

    @Test func aRenameIsAMove() async throws {
        try await play([
            Self.isFile("f"),
            Exchange("MOVE /dav/f", ["Destination: http://127.0.0.1:*", "Overwrite: F"], status(201)),
            look("/dav/d", multistatus(folder("/dav/d/"))),
            Exchange("MOVE /dav/d/", ["Destination: *", "Overwrite: F"], status(201)),
            Self.isFile("f"), Self.isFile("g"), Exchange("MOVE /dav/f", ["Overwrite: T"], status(204)),
            // What comes to be there in the meantime is not replaced.
            Self.isFile("f"), Self.none("g"), Exchange("MOVE /dav/f", ["Overwrite: F"], status(412)),
            Self.isFile("f"),
        ]) { files async throws in
            try await files.rename(Self.f, to: path("é%"), overwrite: false)
            try await files.rename(Self.d, to: path("e"), overwrite: false)
            try await files.rename(Self.f, to: path("g"), overwrite: true)
            await #expect(throws: VFSError.alreadyExists(path("g"))) {
                try await files.rename(Self.f, to: path("g"), overwrite: true)
            }
            try await files.rename(Self.f, to: Self.f, overwrite: true)
        }
    }

    /// `Overwrite: T` would remove the folder with all that is in it.
    @Test func aRenameNeverReplacesAFolder() async throws {
        let isFolder = look("/dav/d", multistatus(folder("/dav/d/")))
        try await play([Self.isFile("f"), isFolder, isFolder, Self.isFile("f")]) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.d)) {
                try await files.rename(Self.f, to: Self.d, overwrite: true)
            }
            await #expect(throws: VFSError.notADirectory(Self.f)) {
                try await files.rename(Self.d, to: Self.f, overwrite: true)
            }
        }
    }

    @Test(arguments: ["MOVE", "COPY"]) func theErrorNamesTheRightPath(method: String) async throws {
        let target = path("x/g")
        for (code, error) in [
            (403, VFSError.permissionDenied(Self.f)), (404, .notFound(Self.f)), (409, .notFound(target)),
            (412, .alreadyExists(target)),
        ] {
            try await play([Self.isFile("f"), Exchange("\(method) /dav/f", ["Overwrite: F"], status(code))]) {
                files async throws in
                await #expect(throws: error) {
                    try await transfer(method, files, to: target)
                }
            }
        }
    }

    /// A proxy can hide from the server which address the client uses.
    @Test(arguments: ["MOVE", "COPY"]) func anotherDestinationIsTriedBehindAProxy(method: String) async throws {
        func go(_ destination: String, _ code: Int) -> Exchange {
            Exchange("\(method) /dav/f", ["Destination: \(destination)", "Overwrite: F"], status(code))
        }
        let first = [Self.isFile("f"), go("http://127.0.0.1:*", 502)]
        for (second, error) in [
            (201, nil), (400, VFSError.serverBusy()), (502, .serverBusy()), (404, .serverBusy()),
        ] {
            try await play(first + [go("/dav/g", second)]) { files async throws in
                var result: VFSError?
                do { try await transfer(method, files, to: path("g")) } catch { result = error as? VFSError }
                #expect(result == error)
            }
        }
        let busy = Exchange("\(method) /dav/f", ["Destination: /dav/g"], status(503, "Retry-After: 120"))
        try await play(first + [busy]) { files async throws in
            await #expect(throws: VFSError.serverBusy(retryAfter: 120)) {
                try await transfer(method, files, to: path("g"))
            }
        }
        // The first request can have been carried out, so the error of the second is not told. The next try tells it.
        try await play(first + [go("/dav/g", 412), Self.isFile("f"), go("/dav/g", 412)]) { files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await transfer(method, files, to: path("g")) }
            await #expect(throws: VFSError.alreadyExists(path("g"))) {
                try await transfer(method, files, to: path("g"))
            }
        }
        // A server can refuse for another reason before it looks at the form, which may then be one that it does not take.
        let normal = "http://127.0.0.1:*"
        let last = [go("/dav/g", 400), go(normal, 201), Self.isFile("f"), go(normal, 201)]
        try await play(first + [go("/dav/g", 404), Self.isFile("f")] + last) { files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await transfer(method, files, to: path("g")) }
            for _ in 0..<2 { try await transfer(method, files, to: path("g")) }
        }
        // Without a `502` it is not about the address.
        try await play([Self.isFile("f"), go("http://127.0.0.1:*", 400)]) { files async throws in
            await #expect(throws: VFSError.other(domain: "webdav", code: 400, message: "HTTP 400")) {
                try await transfer(method, files, to: path("g"))
            }
        }
        // The form that has helped comes first from then on.
        try await play(first + [go("/dav/g", 201), Self.isFile("f"), go("/dav/g", 201)]) { files async throws in
            for _ in 0..<2 { try await transfer(method, files, to: path("g")) }
        }
        let addresses = try WebDAVAddress(URL(string: "https://dav.example:81/a")!).formsOfDestination
        #expect(
            addresses.dropFirst().map { $0.text(path("b"), isFolder: true) } == ["/a/b/", "http://dav.example:81/a/b/"])
    }

    @Test func aLargeFileGetsMoreTime() {
        #expect(WebDAVFileSystem.replyTimeout(for: 0) == .seconds(120))
        #expect(WebDAVFileSystem.replyTimeout(for: 100_000_000_000) == .seconds(10_120))
    }

    @Test func onlyAFileIsCopied() async throws {
        try await play([
            Self.isFile("f"), Exchange("COPY /dav/f", ["Destination: *", "Overwrite: F"], status(201)),
            look("/dav/d", multistatus(folder("/dav/d/"))),
        ]) { files async throws in
            try await files.copyWithinFileSystem(Self.f, to: path("g"), progress: nil)
            await #expect(throws: VFSError.unsupported(operation: "copy folder")) {
                try await files.copyWithinFileSystem(Self.d, to: path("e"), progress: nil)
            }
        }
    }

    // MARK: - Removing

    @Test func onlyAnEmptyFolderIsRemoved() async throws {
        func inside(_ more: String) -> Exchange {
            Exchange("PROPFIND /dav/d", ["Depth: 1"], multistatus(folder("/dav/d/") + more))
        }
        try await play([inside(""), Exchange("DELETE /dav/d/", status(204))]) { files async throws in
            try await files.remove(Self.d)
        }
        // A name that is dropped from a listing, and one without properties, would go too.
        for more in [file("/dav/d/x"), file("/dav/d/%2F"), failed("/dav/d/x", "403 Forbidden")] {
            try await play([inside(more)]) { files async throws in
                await #expect(throws: VFSError.directoryNotEmpty(Self.d)) { try await files.remove(Self.d) }
            }
        }
        // A server that does not know what it is.
        let unknown = Self.kindless("/dav/d/", "404 Not Found") + file("/dav/d/x")
        try await play([Exchange("PROPFIND /dav/d", ["Depth: 1"], multistatus(unknown))]) { files async throws in
            await #expect(throws: VFSError.directoryNotEmpty(Self.d)) { try await files.remove(Self.d) }
        }
        try await play([Self.fileToRemove, Exchange("DELETE /dav/f", status(204))]) { files async throws in
            try await files.remove(Self.f)
        }
    }

    /// It can be a folder with something in it.
    @Test func whatTheServerDoesNotTellTheKindOfIsLeftAlone() async throws {
        let answer = multistatus(Self.kindless("/dav/d", "403 Forbidden"))
        let refused = look("/dav/d", answer)
        try await play([
            Exchange("PROPFIND /dav/d", ["Depth: 1"], answer), Self.isFile("f"), refused, refused, refused, refused,
        ]) { files async throws in
            let error = VFSError.permissionDenied(Self.d)
            await #expect(throws: error) { try await files.remove(Self.d) }
            await #expect(throws: error) { try await files.rename(Self.f, to: Self.d, overwrite: true) }
            await #expect(throws: error) { try await files.rename(Self.d, to: Self.f, overwrite: false) }
            await #expect(throws: error) { _ = try await files.openRead(Self.d, offset: 0) }
            await #expect(throws: error) {
                _ = try await files.openWrite(Self.d, options: WriteOptions(mode: .truncate))
            }
        }
    }

    /// A `207` can hide a failure.
    @Test func aFailureInsideAMultistatusIsOne() async throws {
        func remove(_ answer: String, _ error: VFSError?) async throws {
            try await play([Self.fileToRemove, Exchange("DELETE /dav/f", answer)]) { files async throws in
                let result: VFSError?
                do {
                    try await files.remove(Self.f)
                    result = nil
                } catch { result = error as? VFSError }
                #expect(result == error)
            }
        }
        try await remove(
            multistatus(failed("/dav/f", "204 Gone"), failed("/dav/f", "403 No"), failed("/dav/f", "507 No")),
            .permissionDenied(Self.f))
        try await remove(multistatus(failed("/dav/f", "404 Not Found")), .notFound(Self.f))
        try await remove(multistatus(failed("/dav/f", "204 Gone")), nil)
        try await remove(
            "S: HTTP/1.1 207 Any\nS: Content-Length: {length}\nS:\nS: <a>\n",
            .protocolViolation(detail: "XML that is no WebDAV multistatus"))

        for method in ["MOVE", "COPY"] {
            try await play([
                Self.isFile("f"), Exchange("\(method) /dav/f", multistatus(failed("/dav/g", "423 Locked"))),
            ]) { files async throws in
                await #expect(throws: VFSError.other(domain: "webdav", code: 423, message: "HTTP 423")) {
                    try await transfer(method, files, to: path("g"))
                }
            }
        }
    }

    // MARK: - The rest

    @Test func freeSpaceIsTheQuota() async throws {
        let quota = "<D:quota-available-bytes>12</D:quota-available-bytes>"
        try await play([
            look("/dav/d/", multistatus(folder("/dav/d/", quota))), look("/dav/d/", multistatus(folder("/dav/d/"))),
        ]) { files async throws in
            #expect(try await files.freeSpace(at: Self.d) == 12)
            await #expect(throws: VFSError.unsupported(operation: "freeSpace")) {
                try await files.freeSpace(at: Self.d)
            }
        }
    }

    @Test func whatIsNotOfferedSendsNothing() async throws {
        try await play([]) { files async throws in
            #expect(try files.makeName("e\u{301}").raw == Data("é".utf8))
            for name in ["", ".", "..", "a/b", "a\0"] {
                #expect(throws: VFSError.nameInvalid(name)) { try files.makeName(name) }
            }
            #expect(throws: VFSError.unsupported(operation: "modified")) {
                try files.setAttributes(
                    Self.f,
                    AttributeChanges(
                        modified: Timestamp(seconds: 0, nanoseconds: 0, precision: .second, zoneKnown: true)))
            }
            await #expect(throws: VFSError.unsupported(operation: "remove the root folder")) {
                try await files.remove(.root)
            }
            await #expect(throws: VFSError.unsupported(operation: "removeMany")) {
                try await files.removeMany([Self.f])
            }
        }
    }

    @Test(arguments: [
        (401, VFSError.authenticationFailed(reason: "HTTP 401")), (403, .permissionDenied(f)), (404, .notFound(f)),
        (405, .unsupported(operation: "PROPFIND")), (501, .unsupported(operation: "PROPFIND")), (409, .notFound(f)),
        (412, .alreadyExists(f)), (429, .serverBusy()), (502, .serverBusy()), (503, .serverBusy()),
        (504, .serverBusy()),
        (507, .insufficientSpace), (413, .other(domain: "webdav", code: 413, message: "HTTP 413")),
        (423, .other(domain: "webdav", code: 423, message: "HTTP 423")),
        (500, .other(domain: "webdav", code: 500, message: "HTTP 500")),
        (200, .permissionDenied(f)),
    ])
    func eachStatusHasItsError(code: Int, error: VFSError) async throws {
        try await play([look("/dav/f", status(code))]) { files async throws in
            await #expect(throws: error) { try await files.stat(Self.f, followSymlinks: true) }
        }
    }

    // MARK: - Helpers

    private static func listing(_ name: String, _ answer: String) -> Exchange {
        Exchange("PROPFIND /dav/\(name)/", ["Depth: 1"], answer)
    }

    private static func none(_ name: String) -> Exchange { look("/dav/\(name)", status(404)) }
    private static func isFile(_ name: String) -> Exchange {
        look("/dav/\(name)", multistatus(file("/dav/\(name)")))
    }

    /// The status is that of the property that tells a folder from a file.
    private static func kindless(_ href: String, _ status: String) -> String {
        "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype/></D:prop>"
            + "<D:status>HTTP/1.1 \(status)</D:status></D:propstat></D:response>"
    }

    private static let fileToRemove = Exchange("PROPFIND /dav/f", ["Depth: 1"], multistatus(file("/dav/f")))

    private static func bytes(_ text: String, _ headers: String = "") -> String {
        "S: HTTP/1.1 200 OK\n\(headers)S: Content-Type: a/b\nS: Content-Length: {length}\nS:\nS: \(text)\n"
    }

    private func transfer(_ method: String, _ files: WebDAVFileSystem, to: VFSPath) async throws {
        if method == "MOVE" {
            try await files.rename(Self.f, to: to, overwrite: false)
        } else {
            try await files.copyWithinFileSystem(Self.f, to: to, progress: nil)
        }
    }

    private func read(_ files: WebDAVFileSystem, _ offset: UInt64) async throws -> String {
        let source = try await files.openRead(Self.f, offset: offset)
        var data = Data()
        while let part = try await source.read(upTo: 100) { data += part }
        await source.close()
        return String(decoding: data, as: UTF8.self)
    }
}
