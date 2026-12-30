import Foundation
import HTTPTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import S3Backend

private let mebibyte = 1 << 20
/// The smallest part that a store takes, except for the last one.
private let smallParts = PartSizes(part: 5 << 20)

/// Against `seaweedfs`, and against `garage` in the nightly profile.
@Suite(.serialized, .timeLimit(.minutes(10)))
struct Integration_S3_Multipart {
    @Test(.requires(.s3Main)) func partsOnSeaweedFS() async throws { try await parts(.s3Main) }
    @Test(.requires(.s3Second)) func partsOnGarage() async throws { try await parts(.s3Second) }
    @Test(.requires(.s3Main)) func goingOnOnSeaweedFS() async throws { try await goingOn(.s3Main) }
    @Test(.requires(.s3Second)) func goingOnOnGarage() async throws { try await goingOn(.s3Second) }
    @Test(.requires(.s3Main)) func startingOverOnSeaweedFS() async throws { try await startingOver(.s3Main) }
    @Test(.requires(.s3Second)) func startingOverOnGarage() async throws { try await startingOver(.s3Second) }
    @Test(.requires(.s3Main)) func copyInRangesOnSeaweedFS() async throws { try await copyInRanges(.s3Main) }
    @Test(.requires(.s3Second)) func copyInRangesOnGarage() async throws { try await copyInRanges(.s3Second) }

    /// Three parts and a short one.
    private func parts(_ server: TestServer) async throws {
        try await withFolder(server, sizes: smallParts) { files, folder in
            let content = SeededContent(seed: 6).bytes(at: 0, count: 15 * mebibyte + 1000)
            let file = try folder.appending("a +%é")
            let sink = try await files.openWrite(
                file, options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
            try await write(content, to: sink)
            await #expect(throws: VFSError.notFound(file)) { try await files.stat(file, followSymlinks: false) }
            try await sink.finish()
            let entry = try await files.stat(file, followSymlinks: false)
            #expect(entry.size == UInt64(content.count))
            // By this the end of an upload is recognised whose answer was lost.
            let digests = stride(from: 0, to: content.count, by: 5 * mebibyte).map {
                hexadecimal(Digest.of(content.dropFirst($0).prefix(5 * mebibyte), .md5))
            }
            #expect(entry.backendSpecific["etag"] == multipartETag(digests))
            #expect(Digest.of(try await files.readAll(file), .sha256) == Digest.of(content, .sha256))
        }
    }

    private func goingOn(_ server: TestServer) async throws {
        try await withFolder(server, sizes: smallParts) { files, folder in
            let content = SeededContent(seed: 7).bytes(at: 0, count: 15 * mebibyte + 1000)
            let size = UInt64(content.count)
            let file = try folder.appending("file")
            // Two uploads of one key. "Foreign" is that of another client, started later and with other content.
            func interrupted(_ data: Data) async throws -> String {
                let sink = try await files.openWrite(file, options: WriteOptions(mode: .create, expectedSize: size))
                try await write(data, to: sink)
                await sink.abort()
                return try #require(await sink.uploadID)
            }
            let own = try await interrupted(Data(content.prefix(12 * mebibyte)))
            let foreign = try await interrupted(SeededContent(seed: 11).bytes(at: 0, count: 7 * mebibyte))
            #expect(own != foreign)
            let held = UInt64(10 * mebibyte)
            // Both are asked about before one is completed, because Garage drops the others then.
            #expect(try await files.resumableWriteOffset(file, uploadID: own) == held)
            #expect(try await files.resumableWriteOffset(file, uploadID: foreign) == UInt64(5 * mebibyte))
            #expect(try await files.resumableWriteOffset(try folder.appending("fil"), uploadID: own) == nil)
            for (offset, id) in [(held - 1, own), (held + 1, own), (0, own), (held, foreign), (held, nil)] {
                await #expect(throws: VFSError.unsupported(operation: "resume")) {
                    _ = try await files.openWrite(
                        file, options: WriteOptions(mode: .resume(at: offset), expectedSize: size, uploadID: id))
                }
            }

            // The clock is asked once for each request that succeeds.
            let requests = Mutex(0)
            let counting = S3FileSystem(
                id: files.id,
                client: client(files.client.configuration, secret: try #require(TestEndpoints.s3SecretKey)) {
                    requests.withLock { $0 += 1 }
                    return Date()
                }, sizes: smallParts)
            defer { counting.disconnect() }
            // It learns the region here.
            _ = try await counting.entries(folder)
            let sink = try await counting.openWrite(
                file, options: WriteOptions(mode: .resume(at: held), expectedSize: size, uploadID: own))
            requests.withLock { $0 = 0 }
            try await write(content.dropFirst(Int(held)), to: sink)
            try await sink.finish()
            // The third part, the short one, the look for a folder and the end.
            #expect(requests.withLock { $0 } == 4)
            #expect(try await files.readAll(file) == content)
            #expect(try await files.resumableWriteOffset(file, uploadID: own) == nil)
            // Nothing is expected of the other one. This only cleans up.
            await (try files.openWrite(file, options: WriteOptions(mode: .truncate, uploadID: foreign))).abort()
        }
    }

    /// The object that is there stays, and nothing is left of the upload.
    private func startingOver(_ server: TestServer) async throws {
        try await withFolder(server, sizes: smallParts) { files, folder in
            let file = try folder.appending("file")
            try await files.writeFile(file, Data("old".utf8))
            let sink = try await files.openWrite(file, options: WriteOptions(mode: .truncate))
            try await write(Data(count: 6 * mebibyte), to: sink)
            await sink.abort()
            let id = try #require(await sink.uploadID)
            let held = UInt64(5 * mebibyte)
            // Without the id the upload stays.
            await (try files.openWrite(file, options: WriteOptions(mode: .truncate))).abort()
            #expect(try await files.resumableWriteOffset(file, uploadID: id) == held)
            await (try files.openWrite(file, options: WriteOptions(mode: .truncate, uploadID: id))).abort()
            #expect(try await files.resumableWriteOffset(file, uploadID: id) == nil)
            #expect(try await files.readAll(file) == Data("old".utf8))
        }
    }

    /// The copy keeps what describes the object, as one by CopyObject does.
    private func copyInRanges(_ server: TestServer) async throws {
        let sizes = PartSizes(oneCopy: UInt64(6 * mebibyte), copyPart: UInt64(5 * mebibyte))
        try await withFolder(server, sizes: sizes) { files, folder in
            let content = SeededContent(seed: 8).bytes(at: 0, count: 11 * mebibyte)
            let file = try folder.appending("a +%é")
            let place = try #require(Place(file))
            var request = place.request("PUT")
            request.headers = [
                ("Content-Type", "text/x-test"), ("x-amz-meta-note", "kept"), ("x-amz-tagging", "keep%20it=a%2Bb"),
            ]
            request.body = content
            try await files.client.head(request)

            let copy = try folder.appending("copy")
            let done = Recorder<UInt64>()
            try await files.copyWithinFileSystem(file, to: copy) { done.append($0) }
            #expect(done.values == [5, 10, 11].map { UInt64($0 * mebibyte) })
            #expect(try await files.readAll(copy) == content)
            let head = try await files.client.head(try #require(Place(copy)).request("HEAD"))
            #expect(head["Content-Type"] == "text/x-test")
            #expect(head["x-amz-meta-note"] == "kept")
            // Garage has no tags.
            let uploads = ObjectUploads(client: files.client, place: place)
            let tags = try await uploads.tags(of: try #require(Place(copy)))
            #expect(encodedQuery(tags) == (server.key == TestServer.s3Main.key ? "keep%20it=a%2Bb" : ""))

            let renamed = try folder.appending("renamed")
            try await files.rename(copy, to: renamed, overwrite: false)
            #expect(try await files.stat(renamed, followSymlinks: false).size == UInt64(content.count))
            await #expect(throws: VFSError.notFound(copy)) { try await files.stat(copy, followSymlinks: false) }
        }
    }

    #if canImport(Darwin)
        /// An exit test, so that other suites do not add to the memory that is measured. Not on Linux, where glibc keeps freed
        /// blocks for each thread: resident memory grows there although nothing is held.
        @Test(.requires(.s3Main)) func aLargeUploadStaysSmallInMemory() async {
            let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
                let size: UInt64 = 1 << 30
                let name = FileName(raw: Data("big".utf8))
                let source = SyntheticFileSystem(files: [name: size], seed: 9)
                try await withFolder(.s3Main) { files, folder in
                    let file = try folder.appending("big")
                    let baseline = residentMemory()
                    // A request is in flight during a write, so the look is from outside.
                    let sampler = Task {
                        var peak = 0
                        while !Task.isCancelled {
                            peak = max(peak, residentMemory())
                            try? await Task.sleep(for: .milliseconds(2))
                        }
                        return peak
                    }
                    let input = try await source.openRead(try VFSPath(components: [name]), offset: 0)
                    let sink = try await files.openWrite(file, options: WriteOptions(mode: .create, expectedSize: size))
                    while let data = try await input.read(upTo: mebibyte) { try await sink.write(data) }
                    try await sink.finish()
                    sampler.cancel()
                    let growth = await sampler.value - baseline
                    let report = "S3 upload of \(size) bytes: resident memory grew by \(growth) bytes"
                    print(report)
                    let stored = try await files.stat(file, followSymlinks: false).size
                    if growth > 64 * mebibyte + PartSizes().part || stored != size {
                        Issue.record("\(report), \(stored ?? 0) bytes stored")
                        exit(1)
                    }
                }
            }
            if let result { print(String(decoding: result.standardOutputContent, as: UTF8.self), terminator: "") }
        }
    #endif
}

/// Needs 11 GB of space on the server.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CFM_TEST_NIGHTLY"] == "1"), .timeLimit(.minutes(30)))
struct Nightly_S3_LargeCopy {
    @Test(.requires(.s3Main)) func moreThanOneRequestCanCopy() async throws {
        try await withFolder(.s3Main, sizes: PartSizes(part: PartSizes.largestPart)) { files, folder in
            let size: UInt64 = 5 << 30 + 1
            let name = FileName(raw: Data("big".utf8))
            let source = SyntheticFileSystem(files: [name: size], seed: 10)
            let input = try await source.openRead(try VFSPath(components: [name]), offset: 0)
            let file = try folder.appending("big")
            let sink = try await files.openWrite(file, options: WriteOptions(mode: .create, expectedSize: size))
            var expected = Digest(.sha256)
            while let data = try await input.read(upTo: 4 * mebibyte) {
                expected.update(data)
                try await sink.write(data)
            }
            try await sink.finish()

            let copy = try folder.appending("copy")
            let requests = Mutex(0)
            try await files.copyWithinFileSystem(file, to: copy) { _ in requests.withLock { $0 += 1 } }
            #expect(requests.withLock { $0 } == 11)

            var copied = Digest(.sha256)
            let reader = try await files.openRead(copy, offset: 0)
            while let data = try await reader.read(upTo: 4 * mebibyte) { copied.update(data) }
            await reader.close()
            #expect(copied.finalize() == expected.finalize())
        }
    }
}

/// In the pieces of the engine.
private func write(_ data: Data, to sink: any ByteSink) async throws {
    var rest = data
    while !rest.isEmpty {
        try await sink.write(Data(rest.prefix(mebibyte)))
        rest = rest.dropFirst(mebibyte)
    }
}
