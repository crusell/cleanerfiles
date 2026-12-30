import Foundation
import TestSupport
import Testing
import VFS

private func path(_ string: String) throws -> VFSPath {
    try string.split(separator: "/").reduce(.root) { try $0.appending(String($1)) }
}

private func capabilities(_ change: (inout Capabilities) -> Void) -> Capabilities {
    var result = Capabilities.inMemoryDefault
    change(&result)
    return result
}

private func names(_ fileSystem: any FileSystem, _ directory: VFSPath) async throws -> [String] {
    try await fileSystem.entries(directory).map(\.name.display)
}

private func write(_ fileSystem: any FileSystem, _ target: VFSPath, _ data: Data, _ mode: WriteOptions.Mode)
    async throws
{
    try await fileSystem.writeFile(target, data, options: WriteOptions(mode: mode))
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_InMemoryFileSystem {
    let data = SeededContent(seed: 1).bytes(at: 0, count: 200_000)

    @Test func writeReadAndStat() async throws {
        let fs = InMemoryFileSystem()
        #expect(fs.id == .local)
        #expect(try await fs.capabilities(at: .root) == .inMemoryDefault)
        #expect(try await names(fs, .root).isEmpty)
        #expect(try await fs.stat(.root, followSymlinks: true).kind == .directory)

        let file = try path("a.bin")
        try await write(fs, file, data, .create)
        #expect(try await fs.readAll(file) == data)
        let entry = try await fs.stat(file, followSymlinks: false)
        #expect(entry.kind == .file)
        #expect(entry.size == UInt64(data.count))
        #expect(entry.permissions?.mode == 0o644)
        #expect(!entry.isHidden)
        #expect(try await names(fs, .root) == ["a.bin"])

        await #expect(throws: VFSError.alreadyExists(file)) { try await write(fs, file, Data(), .create) }
        try await write(fs, file, Data("x".utf8), .truncate)
        #expect(try await fs.readAll(file) == Data("x".utf8))

        try await write(fs, path("empty"), Data(), .create)
        #expect(try await fs.stat(path("empty"), followSymlinks: true).size == 0)
        try await write(fs, path(".dot"), Data(), .create)
        #expect(try await fs.stat(path(".dot"), followSymlinks: true).isHidden)

        await #expect(throws: VFSError.notFound(try path("no/file"))) {
            try await write(fs, path("no/file"), Data(), .create)
        }
        await #expect(throws: VFSError.isADirectory(.root)) { try await write(fs, .root, Data(), .truncate) }
    }

    @Test func reading() async throws {
        let fs = InMemoryFileSystem()
        let file = try path("a.bin")
        try await write(fs, file, data, .create)

        let source = try await fs.openRead(file, offset: 0)
        try await write(fs, file, Data("new".utf8), .truncate)
        var read = Data()
        while let chunk = try await source.read(upTo: 65_537) {
            #expect(!chunk.isEmpty && chunk.count <= 65_537)
            read += chunk
        }
        #expect(read == data)
        #expect(try await source.read(upTo: 1) == nil)
        await source.close()

        let tail = try await fs.openRead(file, offset: 1)
        #expect(try await tail.read(upTo: 100) == Data("ew".utf8))
        let atEnd = try await fs.openRead(file, offset: 3)
        #expect(try await atEnd.read(upTo: 100) == nil)

        await #expect(throws: VFSError.notFound(try path("b"))) { _ = try await fs.openRead(path("b"), offset: 0) }
        await #expect(throws: VFSError.isADirectory(.root)) { _ = try await fs.openRead(.root, offset: 0) }
    }

    @Test func cancelledTransfers() async throws {
        let fs = InMemoryFileSystem()
        try await write(fs, path("a"), data, .create)
        let source = try await fs.openRead(path("a"), offset: 0)
        let sink = try await fs.openWrite(path("b"), options: WriteOptions(mode: .create))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: VFSError.cancelled) { _ = try await source.read(upTo: 10) }
            await #expect(throws: VFSError.cancelled) { try await sink.write(Data([1])) }
        }
        await task.value
        await sink.abort()
    }

    @Test func directoriesRemoveAndRename() async throws {
        let fs = InMemoryFileSystem()
        let dir = try path("d")
        try await fs.createDirectory(dir)
        await #expect(throws: VFSError.alreadyExists(dir)) { try await fs.createDirectory(dir) }
        await #expect(throws: VFSError.notFound(try path("x/y"))) { try await fs.createDirectory(path("x/y")) }
        try await write(fs, path("d/f"), Data("f".utf8), .create)
        await #expect(throws: VFSError.directoryNotEmpty(dir)) { try await fs.remove(dir) }
        await #expect(throws: VFSError.notADirectory(try path("d/f"))) { _ = try await names(fs, path("d/f")) }
        await #expect(throws: VFSError.notFound(try path("nope"))) { _ = try await names(fs, path("nope")) }
        await #expect(throws: VFSError.notFound(try path("nope"))) { try await fs.remove(path("nope")) }

        try await fs.rename(dir, to: path("e"), overwrite: false)
        #expect(try await fs.readAll(path("e/f")) == Data("f".utf8))
        try await write(fs, path("g"), Data("g".utf8), .create)
        await #expect(throws: VFSError.alreadyExists(try path("g"))) {
            try await fs.rename(path("e/f"), to: path("g"), overwrite: false)
        }
        try await fs.rename(path("e/f"), to: path("g"), overwrite: true)
        #expect(try await fs.readAll(path("g")) == Data("f".utf8))
        try await fs.rename(path("g"), to: path("g"), overwrite: false)
        #expect(try await fs.readAll(path("g")) == Data("f".utf8))
        await #expect(throws: VFSError.notFound(try path("e/f"))) {
            try await fs.rename(path("e/f"), to: path("h"), overwrite: true)
        }
        await #expect(throws: VFSError.self) { try await fs.rename(path("e"), to: path("e/sub"), overwrite: true) }
        #expect(try await names(fs, .root) == ["e", "g"])
        try await fs.remove(path("e"))
        try await fs.remove(path("g"))
        #expect(try await names(fs, .root).isEmpty)
    }

    @Test func symlinks() async throws {
        let fs = InMemoryFileSystem()
        try await fs.createDirectory(path("d"))
        try await write(fs, path("d/f"), Data("f".utf8), .create)
        try await fs.createSymlink(at: path("link"), target: "d")
        try await fs.createSymlink(at: path("d/abs"), target: "/d/f")
        try await fs.createSymlink(at: path("d/up"), target: "../link/f")
        try await fs.createSymlink(at: path("dangling"), target: "nowhere")
        try await fs.createSymlink(at: path("loop"), target: "loop")
        await #expect(throws: VFSError.alreadyExists(try path("link"))) {
            try await fs.createSymlink(at: path("link"), target: "d")
        }

        for file in ["link/f", "d/abs", "d/up", "link/up"] {
            #expect(try await fs.readAll(path(file)) == Data("f".utf8), "\(file)")
        }
        #expect(try await names(fs, path("link")) == ["abs", "f", "up"])
        let link = try await fs.stat(path("link"), followSymlinks: false)
        #expect(link.kind == .symlink)
        #expect(link.symlinkTarget == "d")
        #expect(try await fs.stat(path("link"), followSymlinks: true).kind == .directory)
        #expect(try await fs.stat(path("dangling"), followSymlinks: false).symlinkTarget == "nowhere")
        await #expect(throws: VFSError.notFound(try path("dangling"))) {
            _ = try await fs.stat(path("dangling"), followSymlinks: true)
        }
        await #expect(throws: VFSError.notFound(try path("loop"))) {
            _ = try await fs.stat(path("loop"), followSymlinks: true)
        }
        await #expect(throws: VFSError.notFound(try path("loop/x"))) { _ = try await fs.readAll(path("loop/x")) }

        try await fs.rename(path("link"), to: path("moved"), overwrite: false)
        try await fs.remove(path("moved"))
        #expect(try await fs.readAll(path("d/f")) == Data("f".utf8))
    }

    @Test func optionalOperations() async throws {
        let fs = InMemoryFileSystem(partSize: 1000)
        let file = try path("a.bin")
        try await write(fs, file, data, .create)

        let progress = Recorder<UInt64>()
        try await fs.copyWithinFileSystem(file, to: path("b")) { progress.append($0) }
        try await write(fs, file, Data(), .truncate)
        #expect(try await fs.readAll(path("b")) == data)
        let reported = progress.values
        #expect(reported == reported.sorted())
        #expect(reported.last == UInt64(data.count))
        await #expect(throws: VFSError.alreadyExists(file)) {
            try await fs.copyWithinFileSystem(path("b"), to: file, progress: nil)
        }

        for algorithm in [ChecksumAlgorithm.crc32, .crc32c, .md5, .sha1, .sha256] {
            #expect(try await fs.checksum(path("b"), algorithm: algorithm) == Digest.of(data, algorithm))
        }
        #expect(try await fs.freeSpace(at: .root) > 0)

        let first = try #require(try await fs.trash(path("b")))
        try await write(fs, path("b"), Data("2".utf8), .create)
        let second = try #require(try await fs.trash(path("b")))
        #expect(first != second)
        #expect(first.parent == (try path(".Trash")))
        #expect(try await fs.readAll(first) == data)
        #expect(try await fs.readAll(second) == Data("2".utf8))
        #expect(try await names(fs, .root) == [".Trash", "a.bin"])

        try await write(fs, path("c"), Data(), .create)
        let failures = try await fs.removeMany([file, path("missing"), path("c")])
        #expect(failures == [try path("missing"): .notFound(try path("missing"))])
        #expect(try await names(fs, .root) == [".Trash"])
    }

    @Test func attributes() async throws {
        let fs = InMemoryFileSystem()
        let file = try path("f")
        let stamp = Timestamp(seconds: 1_000_000, nanoseconds: 5, precision: .nanosecond, zoneKnown: true)
        try await fs.writeFile(file, Data(), options: WriteOptions(mode: .create, modified: stamp, permissions: 0o600))
        var entry = try await fs.stat(file, followSymlinks: true)
        #expect(entry.modified == stamp)
        #expect(entry.permissions?.mode == 0o600)

        let later = Timestamp(seconds: 2_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
        try await fs.setAttributes(file, AttributeChanges(permissions: 0o700))
        entry = try await fs.stat(file, followSymlinks: true)
        #expect(entry.modified == stamp)
        #expect(entry.permissions?.mode == 0o700)
        await #expect(throws: VFSError.unsupported(operation: "owner")) {
            try await fs.setAttributes(file, AttributeChanges(modified: later, owner: "o", locked: true))
        }
        #expect(try await fs.stat(file, followSymlinks: true).modified == stamp)
        try await fs.setAttributes(file, AttributeChanges(modified: later))
        #expect(try await fs.stat(file, followSymlinks: true).modified == later)

        let plain = fs.view(
            capabilities: capabilities {
                $0.posixPermissions = false
                $0.setModified = false
                $0.setModifiedOnWrite = false
            })
        await #expect(throws: VFSError.unsupported(operation: "modified")) {
            try await plain.setAttributes(file, AttributeChanges(modified: stamp, permissions: 0o1))
        }
        await #expect(throws: VFSError.unsupported(operation: "permissions")) {
            try await plain.setAttributes(file, AttributeChanges(permissions: 0o1))
        }
        #expect(try await plain.stat(file, followSymlinks: true).permissions == nil)
        try await plain.writeFile(
            path("g"), Data(), options: WriteOptions(mode: .create, modified: stamp, permissions: 0o600))
        let ignored = try await fs.stat(path("g"), followSymlinks: true)
        #expect(ignored.modified != stamp)
        #expect(ignored.permissions?.mode == 0o644)
    }

    @Test(arguments: [
        (Timestamp.Precision.nanosecond, Int64(1_000_000), Int32(5)),
        (.second, 1_000_000, 0), (.minute, 999_960, 0), (.day, 950_400, 0),
    ])
    func timestampPrecision(precision: Timestamp.Precision, seconds: Int64, nanoseconds: Int32) async throws {
        let fs = InMemoryFileSystem(timestampPrecision: precision)
        let stamp = Timestamp(seconds: 1_000_000, nanoseconds: 5, precision: .nanosecond, zoneKnown: true)
        try await fs.writeFile(path("f"), Data(), options: WriteOptions(mode: .create, modified: stamp))
        let expected = Timestamp(seconds: seconds, nanoseconds: nanoseconds, precision: precision, zoneKnown: true)
        #expect(try await fs.stat(path("f"), followSymlinks: true).modified == expected)
        try await write(fs, path("now"), Data(), .create)
        #expect(try await fs.stat(path("now"), followSymlinks: true).modified?.precision == precision)
    }

    @Test func caseInsensitive() async throws {
        let sensitive = InMemoryFileSystem()
        try await write(sensitive, path("a.txt"), Data("a".utf8), .create)
        try await write(sensitive, path("A.txt"), Data("A".utf8), .create)
        #expect(try await names(sensitive, .root) == ["A.txt", "a.txt"])

        let fs = InMemoryFileSystem(capabilities: capabilities { $0.caseSensitive = false })
        try await fs.createDirectory(path("Dir"))
        try await write(fs, path("dir/a.txt"), Data("a".utf8), .create)
        await #expect(throws: VFSError.alreadyExists(try path("DIR/A.TXT"))) {
            try await write(fs, path("DIR/A.TXT"), Data(), .create)
        }
        try await write(fs, path("dir/A.TXT"), Data("b".utf8), .truncate)
        #expect(try await names(fs, path("DIR")) == ["a.txt"])
        #expect(try await fs.stat(path("dir/A.txt"), followSymlinks: true).name.display == "a.txt")
        try await fs.rename(path("Dir/a.txt"), to: path("Dir/A.txt"), overwrite: false)
        #expect(try await names(fs, path("Dir")) == ["A.txt"])
        await #expect(throws: VFSError.self) { try await fs.rename(path("Dir"), to: path("dir/x"), overwrite: true) }
        try await fs.remove(path("dir/a.TXT"))
        #expect(try await names(fs, path("Dir")).isEmpty)
    }

    @Test func noResume() async throws {
        let fs = InMemoryFileSystem(
            capabilities: capabilities {
                $0.resumeRead = false
                $0.resumeWrite = false
            })
        try await write(fs, path("f"), Data("abc".utf8), .create)
        await #expect(throws: VFSError.unsupported(operation: "resume")) {
            _ = try await fs.openRead(path("f"), offset: 1)
        }
        await #expect(throws: VFSError.unsupported(operation: "resume")) {
            try await write(fs, path("f"), Data("d".utf8), .resume(at: 3))
        }
        let sink = try await fs.openWrite(path("g"), options: WriteOptions(mode: .create))
        try await sink.write(Data("abc".utf8))
        await sink.abort()
        #expect(try await names(fs, .root) == ["f"])
    }

    @Test func resumeWithVisiblePartialData() async throws {
        let fs = InMemoryFileSystem(partSize: 4)
        let file = try path("f")
        let sink = try await fs.openWrite(file, options: WriteOptions(mode: .create))
        try await sink.write(Data("abcdef".utf8))
        #expect(try await fs.stat(file, followSymlinks: true).size == 6)
        await sink.abort()
        #expect(try await fs.readAll(file) == Data("abcdef".utf8))
        #expect(try await fs.resumableWriteOffset(file) == nil)
        await #expect(throws: VFSError.self) { try await write(fs, file, Data("x".utf8), .resume(at: 4)) }
        #expect(try await fs.readAll(file) == Data("abcdef".utf8))
        try await write(fs, file, Data("gh".utf8), .resume(at: 6))
        #expect(try await fs.readAll(file) == Data("abcdefgh".utf8))
    }

    @Test func resumeWithAtomicPublishing() async throws {
        let fs = InMemoryFileSystem(capabilities: capabilities { $0.sinkPublishesAtomically = true }, partSize: 4)
        let file = try path("f")
        func interrupt(_ bytes: String, _ mode: WriteOptions.Mode) async throws -> String? {
            let id = try await interrupted(fs, file, bytes, WriteOptions(mode: mode))
            #expect(try await names(fs, .root).isEmpty)
            return id
        }
        func resume(at offset: UInt64, _ id: String?, _ bytes: String) async throws {
            let options = WriteOptions(mode: .resume(at: offset), uploadID: id)
            let sink = try await fs.openWrite(file, options: options)
            try await sink.write(Data(bytes.utf8))
            try await sink.finish()
        }
        #expect(try await interrupt("abc", .create) == nil)
        #expect(try await fs.resumableWriteOffset(file) == nil)
        let first = try #require(try await interrupt("abcdefghij", .create))
        #expect(try await fs.resumableWriteOffset(file, uploadID: first) == 8)
        let id = try #require(try await interrupt("klmnop", .truncate))
        #expect(try await fs.resumableWriteOffset(file, uploadID: id) == 4)
        await #expect(throws: VFSError.self) { try await resume(at: 6, id, "") }
        // Without an id it is not known whose upload that would be.
        await #expect(throws: VFSError.unsupported(operation: "resume")) { try await resume(at: 4, nil, "qr") }
        try await resume(at: 4, id, "qr")
        #expect(try await fs.readAll(file) == Data("klmnqr".utf8))
        // As on S3, only an interrupted write can be continued, not a finished file.
        await #expect(throws: VFSError.unsupported(operation: "resume")) { try await resume(at: 6, id, "s") }
        #expect(try await fs.readAll(file) == Data("klmnqr".utf8))
        #expect(try await fs.resumableWriteOffset(file, uploadID: id) == nil)

        let sink = try await fs.openWrite(path("g"), options: WriteOptions(mode: .create))
        try await sink.finish()
        #expect(try await fs.stat(path("g"), followSymlinks: true).size == 0)
    }

    @Test func removingADirectoryForgetsItsInterruptedWrites() async throws {
        let fs = InMemoryFileSystem(capabilities: capabilities { $0.sinkPublishesAtomically = true }, partSize: 4)
        let directory = try path("d")
        let file = try directory.appending(FileName(raw: Data("f".utf8)))
        try await fs.createDirectory(directory)
        let sink = try await fs.openWrite(file, options: WriteOptions(mode: .create))
        try await sink.write(Data("abcd".utf8))
        await sink.abort()
        #expect(try await fs.resumableWriteOffset(file) == 4)
        try await fs.remove(directory)
        try await fs.createDirectory(directory)
        #expect(try await fs.resumableWriteOffset(file) == nil)
    }

    @Test func removeByKindTakesOnlyThatKind() async throws {
        let fs = InMemoryFileSystem()
        let (file, directory, link) = (try path("f"), try path("d"), try path("l"))
        try await write(fs, file, Data("f".utf8), .create)
        try await fs.createDirectory(directory)
        try await fs.createSymlink(at: link, target: "d")

        await #expect(throws: VFSError.notADirectory(file)) { try await fs.remove(file, isDirectory: true) }
        await #expect(throws: VFSError.isADirectory(directory)) { try await fs.remove(directory, isDirectory: false) }
        // A link is not a directory, also when it leads to one.
        await #expect(throws: VFSError.notADirectory(link)) { try await fs.remove(link, isDirectory: true) }
        #expect(try await names(fs, .root) == ["d", "f", "l"])

        try await fs.remove(link, isDirectory: false)
        try await fs.remove(file, isDirectory: false)
        try await fs.remove(directory, isDirectory: true)
        #expect(try await names(fs, .root).isEmpty)
        for isDirectory in [false, true] {
            await #expect(throws: VFSError.notFound(file)) { try await fs.remove(file, isDirectory: isDirectory) }
        }
    }

    /// A sink of a publishing file system with parts of 4 bytes, after it has written `bytes` and been aborted.
    private func interrupted(
        _ fs: InMemoryFileSystem, _ file: VFSPath, _ bytes: String, _ options: WriteOptions
    ) async throws -> String? {
        let sink = try await fs.openWrite(file, options: options)
        try await sink.write(Data(bytes.utf8))
        await sink.abort()
        return await sink.uploadID
    }

    @Test func interruptedWritesAreKeptByTheirUploadID() async throws {
        let fs = InMemoryFileSystem(capabilities: capabilities { $0.sinkPublishesAtomically = true }, partSize: 4)
        let (file, other) = (try path("f"), try path("g"))
        let create = WriteOptions(mode: .create)
        let a = try #require(try await interrupted(fs, file, "aaaabbbb", create))
        let b = try #require(try await interrupted(fs, file, "ccccdd", create))
        let elsewhere = try #require(try await interrupted(fs, other, "gggg", create))
        #expect(Set([a, b, elsewhere]).count == 3)
        #expect(try await fs.resumableWriteOffset(file, uploadID: a) == 8)
        #expect(try await fs.resumableWriteOffset(file, uploadID: b) == 4)
        #expect(try await fs.resumableWriteOffset(file, uploadID: elsewhere) == nil)
        #expect(try await fs.resumableWriteOffset(file, uploadID: "unknown") == nil)
        // The newest upload of the path, as before.
        #expect(try await fs.resumableWriteOffset(file) == 4)

        // Another length than the upload holds, the upload of another path and an unknown one.
        for (offset, id) in [(4, a), (8, b), (4, elsewhere), (4, "unknown")] {
            let options = WriteOptions(mode: .resume(at: UInt64(offset)), uploadID: id)
            let refusal = await #expect(throws: VFSError.self) { _ = try await fs.openWrite(file, options: options) }
            guard case .unsupported = refusal else {
                Issue.record("resume at \(offset) of upload \(id): \(String(describing: refusal))")
                continue
            }
        }

        let sink = try await fs.openWrite(file, options: WriteOptions(mode: .resume(at: 8), uploadID: a))
        #expect(await sink.uploadID == a)
        try await sink.write(Data("ee".utf8))
        try await sink.finish()
        #expect(try await fs.readAll(file) == Data("aaaabbbbee".utf8))
        #expect(await sink.uploadID == nil)
        // Only the own upload is gone.
        #expect(try await fs.resumableWriteOffset(file, uploadID: a) == nil)
        #expect(try await fs.resumableWriteOffset(file, uploadID: b) == 4)
        #expect(try await fs.resumableWriteOffset(other, uploadID: elsewhere) == 4)
    }

    @Test func createLeavesUploadsAloneWhereWritesCanBeResumed() async throws {
        let publishing = capabilities { $0.sinkPublishesAtomically = true }
        let fs = InMemoryFileSystem(capabilities: publishing, partSize: 4)
        let file = try path("f")
        let id = try #require(try await interrupted(fs, file, "aaaa", WriteOptions(mode: .create)))

        try await write(fs, file, Data("new".utf8), .create)
        #expect(try await fs.resumableWriteOffset(file, uploadID: id) == 4)
        try await fs.rename(file, to: path("g"), overwrite: false)

        // A view that cannot resume writes is a server that keeps no parts.
        var without = publishing
        without.resumeWrite = false
        try await write(fs.view(capabilities: without), file, Data("new".utf8), .create)
        #expect(try await fs.resumableWriteOffset(file, uploadID: id) == nil)
    }

    @Test func truncateGivesUpOnlyTheUploadThatItNames() async throws {
        let fs = InMemoryFileSystem(capabilities: capabilities { $0.sinkPublishesAtomically = true }, partSize: 4)
        let (file, other) = (try path("f"), try path("g"))
        let create = WriteOptions(mode: .create)
        let a = try #require(try await interrupted(fs, file, "aaaa", create))
        let b = try #require(try await interrupted(fs, file, "bbbb", create))
        let elsewhere = try #require(try await interrupted(fs, other, "gggg", create))

        for id in [b, elsewhere, "unknown"] {
            _ = try await interrupted(fs, file, "", WriteOptions(mode: .truncate, uploadID: id))
        }
        #expect(try await fs.resumableWriteOffset(file, uploadID: a) == 4)
        #expect(try await fs.resumableWriteOffset(file, uploadID: b) == nil)
        #expect(try await fs.resumableWriteOffset(other, uploadID: elsewhere) == 4)

        // Without an id, all uploads stay, also when the write finishes.
        _ = try await interrupted(fs, file, "", WriteOptions(mode: .truncate))
        try await write(fs, file, Data("new".utf8), .truncate)
        #expect(try await fs.resumableWriteOffset(file, uploadID: a) == 4)
        #expect(try await fs.resumableWriteOffset(other, uploadID: elsewhere) == 4)
    }

    @Test func aSinkHasAnUploadIDWhileThereIsSomethingToName() async throws {
        let fs = InMemoryFileSystem(capabilities: capabilities { $0.sinkPublishesAtomically = true }, partSize: 4)
        let file = try path("f")

        // One part is expected to hold all of it: nothing to name until a part is whole.
        let small = try await fs.openWrite(file, options: WriteOptions(mode: .create, expectedSize: 4))
        #expect(await small.uploadID == nil)
        try await small.write(Data("abc".utf8))
        #expect(await small.uploadID == nil)
        try await small.write(Data("d".utf8))
        let id = try #require(await small.uploadID)
        await small.abort()
        #expect(await small.uploadID == id)

        // More than one part: from opening, and gone if nothing was kept.
        let large = try await fs.openWrite(file, options: WriteOptions(mode: .create, expectedSize: 5))
        let early = try #require(await large.uploadID)
        #expect(early != id)
        #expect(try await fs.resumableWriteOffset(file, uploadID: early) == nil)
        try await large.write(Data("abc".utf8))
        await large.abort()
        #expect(await large.uploadID == nil)
    }

    @Test(arguments: [(false, true), (true, false), (false, false)])
    func aSinkWithoutResumablePublishingHasNoUploadID(publishes: Bool, resumes: Bool) async throws {
        let fs = InMemoryFileSystem(
            capabilities: capabilities {
                $0.sinkPublishesAtomically = publishes
                $0.resumeWrite = resumes
            }, partSize: 4)
        let file = try path("f")
        let sink = try await fs.openWrite(file, options: WriteOptions(mode: .create, expectedSize: 12))
        #expect(await sink.uploadID == nil)
        try await sink.write(Data("abcdefgh".utf8))
        #expect(await sink.uploadID == nil)
        await sink.abort()
        #expect(await sink.uploadID == nil)
        #expect(try await fs.resumableWriteOffset(file, uploadID: "1") == nil)
    }

    @Test func readOnly() async throws {
        let filled = InMemoryFileSystem()
        try await write(filled, path("f"), Data("f".utf8), .create)
        let fs = filled.view(
            capabilities: capabilities {
                $0.readOnly = true
                $0.trash = false
                $0.symlinks = false
            })
        #expect(fs.id == filled.id)
        let file = try path("f")
        let other = try path("o")
        await #expect(throws: VFSError.readOnly) { try await write(fs, other, Data(), .create) }
        await #expect(throws: VFSError.readOnly) { try await fs.createDirectory(other) }
        await #expect(throws: VFSError.readOnly) { try await fs.remove(file) }
        await #expect(throws: VFSError.readOnly) { try await fs.rename(file, to: other, overwrite: false) }
        await #expect(throws: VFSError.readOnly) {
            try await fs.setAttributes(file, AttributeChanges(owner: "o"))
        }
        await #expect(throws: VFSError.readOnly) {
            try await fs.copyWithinFileSystem(file, to: other, progress: nil)
        }
        await #expect(throws: VFSError.readOnly) { _ = try await fs.trash(file) }
        await #expect(throws: VFSError.readOnly) { _ = try await fs.removeMany([file]) }
        await #expect(throws: VFSError.readOnly) { _ = try await fs.removeMany([]) }
        await #expect(throws: VFSError.readOnly) { try await fs.createSymlink(at: other, target: "f") }
        #expect(try await fs.readAll(file) == Data("f".utf8))
        #expect(try await names(filled, .root) == ["f"])
    }

    @Test func missingCapabilities() async throws {
        let fs = InMemoryFileSystem(
            capabilities: capabilities {
                $0.bulkRemove = false
                $0.copyWithinFileSystem = false
                $0.checksums = [.md5]
                $0.symlinks = false
                $0.trash = false
                $0.freeSpace = false
            })
        try await write(fs, path("f"), Data(), .create)
        let file = try path("f")
        func unsupported(_ operation: String, _ body: () async throws -> Void) async {
            await #expect(throws: VFSError.unsupported(operation: operation)) { try await body() }
        }
        await unsupported("removeMany") { _ = try await fs.removeMany([file]) }
        await unsupported("removeMany") { _ = try await fs.removeMany([]) }
        await unsupported("copyWithinFileSystem") {
            try await fs.copyWithinFileSystem(file, to: path("g"), progress: nil)
        }
        await unsupported("checksum") { _ = try await fs.checksum(file, algorithm: .sha1) }
        await unsupported("createSymlink") { try await fs.createSymlink(at: path("l"), target: "f") }
        await unsupported("trash") { _ = try await fs.trash(file) }
        await unsupported("freeSpace") { _ = try await fs.freeSpace(at: .root) }
        #expect(try await names(fs, .root) == ["f"])
    }

    @Test func capabilitiesDifferByPath() async throws {
        let locked = try path("locked")
        let open = try path("open")
        let fs = InMemoryFileSystem { path in
            capabilities { $0.readOnly = path.components.first == locked.components.first }
        }
        #expect(try await fs.capabilities(at: locked).readOnly)
        #expect(try await !fs.capabilities(at: open).readOnly)
        await #expect(throws: VFSError.readOnly) { try await fs.createDirectory(locked) }
        try await fs.createDirectory(open)
        await #expect(throws: VFSError.readOnly) {
            try await fs.rename(open, to: locked, overwrite: false)
        }
    }

    @Test func deniedPaths() async throws {
        let fs = InMemoryFileSystem()
        try await fs.createDirectory(path("d"))
        try await write(fs, path("f"), Data(), .create)
        try await fs.createSymlink(at: path("l"), target: "f")
        await fs.deny(try path("d"))
        await fs.deny(try path("f"))
        let dir = try path("d")
        let file = try path("f")
        await #expect(throws: VFSError.permissionDenied(dir)) { _ = try await names(fs, dir) }
        await #expect(throws: VFSError.permissionDenied(file)) { _ = try await fs.readAll(file) }
        await #expect(throws: VFSError.permissionDenied(try path("l"))) { _ = try await fs.readAll(path("l")) }
        await #expect(throws: VFSError.permissionDenied(file)) { try await write(fs, file, Data(), .truncate) }
        await #expect(throws: VFSError.permissionDenied(file)) { try await fs.remove(file) }
        let failures = try await fs.removeMany([file])
        #expect(failures == [file: .permissionDenied(file)])
        #expect(try await names(fs, .root) == ["d", "f", "l"])
    }

    @Test(arguments: ["", ".", "..", "a/b", "a\0b"])
    func invalidNames(name: String) async throws {
        await #expect(throws: VFSError.nameInvalid(name)) { _ = try await InMemoryFileSystem().makeName(name) }
    }

    @Test func validName() async throws {
        #expect(try await InMemoryFileSystem().makeName("é 🎈").raw == Data("é 🎈".utf8))
    }

    @Test func listYieldsBatchesAndStopsWhenCancelled() async throws {
        let fs = InMemoryFileSystem(listBatchSize: 10)
        for index in 0..<25 {
            try await write(fs, path("\(index)"), Data(), .create)
        }
        var sizes: [Int] = []
        for try await batch in fs.list(.root) {
            sizes.append(batch.count)
        }
        #expect(sizes == [10, 10, 5])

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var count = 0
            for try await batch in fs.list(.root) {
                count += batch.count
            }
            return count
        }
        #expect(try await task.value == 0)
    }

    @Test func concurrentMixedOperations() async throws {
        let fs = InMemoryFileSystem(partSize: 512, listBatchSize: 7)
        let bytes = SeededContent(seed: 9).bytes(at: 0, count: 3000)
        try await fs.createDirectory(path("shared"))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<100 {
                group.addTask {
                    let directory = try path("d\(index)")
                    try await fs.createDirectory(directory)
                    let file = try directory.appending("f")
                    try await write(fs, file, bytes, .create)
                    try await fs.copyWithinFileSystem(file, to: path("shared/\(index)"), progress: nil)
                    #expect(try await fs.readAll(file) == bytes)
                    _ = try await fs.stat(file, followSymlinks: true)
                    _ = try await names(fs, path("shared"))
                    _ = try await names(fs, .root)
                    try await fs.rename(file, to: directory.appending("g"), overwrite: false)
                    try await fs.removeTree(directory)
                }
            }
            try await group.waitForAll()
        }
        #expect(try await names(fs, .root) == ["shared"])
        #expect(try await names(fs, path("shared")).count == 100)
    }
}
