import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// The chunked upload and the modification date of Nextcloud, against scripted answers.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_WebDAV_NextcloudChunks {
    private static let root = "remote.php/dav/files/demo"
    private static let f = path("f")
    private static let size = 64 << 20 + 5
    private static let chunk = 32 << 20
    private static let uploads = "/remote.php/dav/uploads/demo/new"
    /// Goes with every request that belongs to the upload.
    private static let always = ["Destination: http://127.0.0.1:*", "OC-Total-Length: \(size)"]
    private static let none = look("/\(root)/f", status(404))
    private static let make = Exchange("MKCOL \(uploads)/", always, status(201))
    private static let clear = Exchange("DELETE \(uploads)/", status(204))
    private static let remove = Exchange("DELETE /\(root)/f", status(204))
    private static let modified = Timestamp(
        seconds: 1_500_000_000, nanoseconds: 7, precision: .nanosecond, zoneKnown: true)

    /// The server closes the connection after a body that it only counts, which it has to say.
    private static func there(size: Int) -> Exchange {
        look("/\(root)/f", multistatus(file("/\(root)/f", size: size)))
    }

    private static func put(_ number: Int, _ size: Int, _ code: Int = 201) -> Exchange {
        Exchange(
            "PUT \(uploads)/0000\(number)", always + ["Content-Length: \(size)", "no Expect"],
            "C: {bytes \(size)}\n" + status(code, "Connection: close"))
    }

    private static func move(_ headers: [String] = [], _ answer: String) -> Exchange {
        Exchange("MOVE \(uploads)/.file", always + headers, answer)
    }

    private func play(_ exchanges: [Exchange], _ body: (WebDAVFileSystem) async throws -> Void) async throws {
        try await WebDAVBackendTests.play(exchanges, root: Self.root, profile: .nextcloud, body)
    }

    private func write(_ files: WebDAVFileSystem, _ mode: WriteOptions.Mode = .create, sending count: Int = size)
        async throws
    {
        try await files.writeFile(
            Self.f, Data(count: count),
            options: WriteOptions(mode: mode, expectedSize: UInt64(Self.size), modified: Self.modified))
    }

    private static let chunks = [make, put(1, chunk), put(2, chunk), put(3, 5)]

    @Test func aLargeFileGoesInChunks() async throws {
        let accepted = status(201, "X-OC-MTime: accepted")
        try await play([Self.none] + Self.chunks + [Self.move(["Overwrite: F", "X-OC-Mtime: 1500000000"], accepted)]) {
            files async throws in
            try await write(files)
        }
        let old = Self.there(size: 1)
        let replaced = status(204, "X-OC-MTime: accepted")
        try await play([old] + Self.chunks + [old, Self.move(["Overwrite: T"], replaced)]) { files async throws in
            try await write(files, .truncate)
        }
    }

    /// Below 64 MiB, of unknown size, or where the server has no folder for it.
    @Test func otherFilesGoInOnePiece() async throws {
        let date = "X-OC-Mtime: 1500000000"
        for size in [UInt64(1), nil] {
            let put = Exchange(
                "PUT /\(Self.root)/f", [date, "If-None-Match: *"], body: "x",
                status(201, "X-OC-MTime: accepted"))
            try await play([Self.none, put]) { files async throws in
                try await files.writeFile(
                    Self.f, Data("x".utf8),
                    options: WriteOptions(mode: .create, expectedSize: size, modified: Self.modified))
            }
        }
        for (root, profile) in [("remote.php/webdav", WebDAVProfile.nextcloud), (Self.root, .ownCloud)] {
            // Refused before the content, so that it does not have to be sent.
            let put = Exchange(
                "PUT /\(root)/f", [date, "Content-Length: \(Self.size)"],
                "C: {bytes 0}\n" + status(403, "Connection: close"))
            try await WebDAVBackendTests.play(
                [look("/\(root)/f", status(404)), put], root: root, profile: profile
            ) { files async throws in
                await #expect(throws: VFSError.permissionDenied(Self.f)) { try await write(files) }
            }
        }
    }

    @Test func onlyACloudGetsADateThatItTakes() async throws {
        let put = Exchange("PUT /\(Self.root)/f", ["no X-OC-Mtime"], status(201))
        for (profile, seconds) in [(WebDAVProfile.generic, 1_500_000_000), (.nextcloud, 86_400), (.nextcloud, -1)] {
            try await WebDAVBackendTests.play([Self.none, put], root: Self.root, profile: profile) {
                files async throws in
                let date = Timestamp(seconds: Int64(seconds), nanoseconds: 0, precision: .second, zoneKnown: true)
                let options = WriteOptions(mode: .create, modified: date)
                guard profile == .nextcloud else { return try await files.writeFile(Self.f, Data(), options: options) }
                await #expect(throws: VFSError.attributesNotSet) {
                    try await files.writeFile(Self.f, Data(), options: options)
                }
            }
        }
    }

    /// The file is complete, so `abort` leaves it.
    @Test func aDateThatIsNotTakenIsReported() async throws {
        let put = Exchange("PUT /\(Self.root)/f", ["X-OC-Mtime: 1500000000"], status(201))
        let isLost = VFSError.attributesNotSet
        for profile in [WebDAVProfile.nextcloud, .ownCloud] {
            try await WebDAVBackendTests.play([Self.none, put], root: Self.root, profile: profile) {
                files async throws in
                await #expect(throws: isLost) {
                    try await files.writeFile(
                        Self.f, Data(), options: WriteOptions(mode: .create, modified: Self.modified))
                }
            }
        }
        try await play([Self.none] + Self.chunks + [Self.move([], status(201))]) { files async throws in
            await #expect(throws: isLost) { try await write(files) }
        }
    }

    private static let half = Exchange(
        "PUT \(uploads)/00001", always, "C: {bytes 1000000}\nS: HTTP/1.1 100 Continue\nS:\nC: close\n")

    /// The folder of the upload goes, and nothing else.
    @Test func anAbortedUploadRemovesItsFolder() async throws {
        try await play([Self.none, Self.make, Self.half, Self.clear]) { files async throws in
            let sink = try await files.openWrite(
                Self.f, options: WriteOptions(mode: .create, expectedSize: UInt64(Self.size)))
            try await sink.write(Data(count: 2_000_000))
            await sink.abort()
        }
    }

    /// Nobody may take what has arrived for the whole file.
    @Test func anotherSizeIsNeverMadeAFile() async throws {
        for (count, chunks) in [(2_000_000, [Self.make, Self.half]), (Self.size + 1, Self.chunks)] {
            try await play([Self.none] + chunks + [Self.clear]) { files async throws in
                await #expect(throws: VFSError.self) { try await write(files, sending: count) }
            }
        }
    }

    @Test(arguments: [(507, VFSError.quotaExceeded), (403, .permissionDenied(f)), (503, .serverBusy())])
    func aRefusedChunkRemovesTheFolder(code: Int, error: VFSError) async throws {
        try await play([Self.none, Self.make, Self.put(1, Self.chunk, code), Self.clear]) {
            files async throws in
            await #expect(throws: error) { try await write(files) }
        }
        let refused = Exchange("MKCOL \(Self.uploads)/", status(code))
        try await play([Self.none, refused, Self.clear]) { files async throws in
            await #expect(throws: error) { try await write(files) }
        }
    }

    /// After a clear refusal the file is of somebody else. Else only one of the same size counts as ours.
    @Test func whatTheLastStepMayHaveMadeIsRemoved() async throws {
        func failed(_ code: Int) -> [Exchange] {
            [Self.none] + Self.chunks + [Self.move(["Overwrite: F"], status(code)), Self.clear]
        }
        for (code, error) in [(412, VFSError.alreadyExists(Self.f)), (507, .quotaExceeded)] {
            try await play(failed(code)) { files async throws in
                await #expect(throws: error) { try await write(files) }
            }
        }
        for (found, removal) in [(Self.size, [Self.remove]), (Self.size - 1, [])] {
            try await play(failed(503) + [Self.there(size: found)] + removal) { files async throws in
                await #expect(throws: VFSError.serverBusy()) { try await write(files) }
            }
        }
    }

    /// A proxy that does not wait for the end answers in place of the server, which goes on.
    @Test func aLostAnswerIsNoFailureYet() async throws {
        let isBusy = look("\(Self.uploads)/", multistatus(folder("\(Self.uploads)/")))
        let isGone = look("\(Self.uploads)/", status(404))
        let lost = [Self.none] + Self.chunks + [Self.move([], status(504)), isBusy, isGone]
        try await play(lost + [Self.there(size: Self.size)]) { files async throws in try await write(files) }
        // Too busy to answer for a while.
        let isSlow = look("\(Self.uploads)/", status(503))
        let busy = Array(repeating: isSlow, count: ChunkedUpload.mostFailures - 1)
        let answers = busy + [isBusy] + busy + [isGone, Self.there(size: Self.size)]
        try await play([Self.none] + Self.chunks + [Self.move([], status(504))] + answers) { files async throws in
            try await write(files)
        }
        let other = Self.there(size: 1)
        try await play(lost + [other, Self.clear, other]) { files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await write(files) }
        }
        // The server itself cannot be reached.
        let noAnswer = Array(repeating: look("\(Self.uploads)/", status(502)), count: ChunkedUpload.mostFailures)
        let down = [Self.none] + Self.chunks + [Self.move([], status(502))] + noAnswer
        try await play(down + [Self.clear, look("/\(Self.root)/f", status(502))]) { files async throws in
            await #expect(throws: VFSError.serverBusy()) { try await write(files) }
        }
    }

    /// The upload takes long, and another client can make something there.
    @Test func whatIsReplacedIsLookedAtAtTheEnd() async throws {
        let folder = look("/\(Self.root)/f", multistatus(folder("/\(Self.root)/f/")))
        try await play([Self.none] + Self.chunks + [folder, Self.clear]) { files async throws in
            await #expect(throws: VFSError.isADirectory(Self.f)) { try await write(files, .truncate) }
        }
        let made = [Self.there(size: 1), Self.move(["Overwrite: T"], status(204, "X-OC-MTime: accepted"))]
        try await play([Self.none] + Self.chunks + made) { files async throws in try await write(files, .truncate) }
    }

    @Test func itCannotBeResumed() async throws {
        try await play([]) { files async throws in
            await #expect(throws: VFSError.unsupported(operation: "resume")) {
                _ = try await files.openWrite(
                    Self.f, options: WriteOptions(mode: .resume(at: 1), expectedSize: UInt64(Self.size)))
            }
        }
    }
}
