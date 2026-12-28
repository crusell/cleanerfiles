import Foundation
import TestSupport
import Testing
import VFS

private let big: UInt64 = 5 << 30  // 5 GiB
private let mebibyte = 1 << 20

private func fileName(_ string: String) -> FileName { FileName(raw: Data(string.utf8)) }

private func path(_ string: String) throws -> VFSPath {
    try VFSPath(components: [fileName(string)])
}

private func synthetic(seed: UInt64 = 1, size: UInt64 = big) -> SyntheticFileSystem {
    SyntheticFileSystem(files: [fileName("big"): size], seed: seed)
}

/// Reads `count` bytes from `offset`, asking for `chunk` bytes at a time.
private func read(_ fileSystem: SyntheticFileSystem, at offset: UInt64, count: Int, chunk: Int) async throws -> Data {
    let source = try await fileSystem.openRead(path("big"), offset: offset)
    var result = Data()
    while result.count < count, let data = try await source.read(upTo: min(chunk, count - result.count)) {
        result.append(data)
    }
    await source.close()
    return result
}

/// The size of the write test. Without CryptoKit the hashes are pure Swift, which would take hours for 5 GiB in a debug
/// build; bytes that were kept in memory would still show above the limit.
#if canImport(CryptoKit)
    private let writeSize = big
#else
    private let writeSize: UInt64 = 32 << 20
#endif

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_SyntheticFileSystem {
    @Test func listsAndStatsItsFiles() async throws {
        let fs = SyntheticFileSystem(files: [fileName("a"): 1, fileName("b"): big], seed: 1)
        #expect(fs.id == .local)
        var sizes: [String: UInt64?] = [:]
        for entry in try await fs.entries(.root) {
            sizes[entry.name.display] = entry.size
        }
        #expect(sizes == ["a": 1, "b": big])
        #expect(try await fs.stat(.root, followSymlinks: true).kind == .directory)
        #expect(try await fs.stat(path("b"), followSymlinks: true).size == big)
        #expect(try await fs.makeName("new") == fileName("new"))
        await #expect(throws: VFSError.nameInvalid("a/b")) { try await fs.makeName("a/b") }
        await #expect(throws: VFSError.notFound(try path("c"))) { try await fs.stat(path("c"), followSymlinks: true) }
        await #expect(throws: VFSError.notFound(try path("c"))) { try await fs.openRead(path("c"), offset: 0) }
    }

    @Test func listsManyFilesInSeveralBatches() async throws {
        let names = (0..<1_234).map { fileName("f\($0)") }
        let fs = SyntheticFileSystem(files: Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }), seed: 1)
        for name in [names[0], fileName("new")] {
            let sink = try await fs.openWrite(
                try VFSPath(components: [name]), options: WriteOptions(mode: .truncate))
            try await sink.write(Data("ab".utf8))
            try await sink.finish()
        }
        var batches = 0
        var sizes: [FileName: UInt64?] = [:]
        var count = 0
        for try await batch in fs.list(.root) {
            #expect(batch.count <= 500)
            batches += 1
            count += batch.count
            for entry in batch { sizes[entry.name] = entry.size }
        }
        #expect(batches > 1)
        #expect(count == 1_235)
        #expect(Set(sizes.keys) == Set(names + [fileName("new")]))
        #expect(sizes[names[0]] == 2)
        #expect(sizes[fileName("new")] == 2)
        #expect(sizes[names[1]] == 1)
    }

    @Test func saysWhatItCanDo() async throws {
        let fs = synthetic()
        let capabilities = try await fs.capabilities(at: .root)
        #expect(capabilities.resumeRead)
        #expect(!capabilities.resumeWrite && !capabilities.readOnly && !capabilities.trash)
        #expect(!capabilities.bulkRemove && !capabilities.copyWithinFileSystem && !capabilities.freeSpace)
        await #expect(throws: VFSError.unsupported(operation: "createDirectory")) {
            try await fs.createDirectory(path("d"))
        }
        await #expect(throws: VFSError.unsupported(operation: "remove")) { try await fs.remove(path("big")) }
        await #expect(throws: VFSError.unsupported(operation: "rename")) {
            try await fs.rename(path("big"), to: path("d"), overwrite: false)
        }
        await #expect(throws: VFSError.unsupported(operation: "setAttributes")) {
            try await fs.setAttributes(path("big"), AttributeChanges(permissions: 0o600))
        }
        await #expect(throws: VFSError.unsupported(operation: "resume")) {
            try await fs.openWrite(path("big"), options: WriteOptions(mode: .resume(at: 1)))
        }
    }

    @Test func aFinishedWriteIsCountedAndHashed() async throws {
        let fs = synthetic(size: 10)
        let data = Data("hello".utf8)
        let sink = try await fs.openWrite(path("new"), options: WriteOptions(mode: .create))
        try await sink.write(data)
        #expect(await fs.written(try path("new")) == nil)
        try await sink.finish()
        let written = try #require(await fs.written(try path("new")))
        #expect(written.byteCount == 5)
        #expect(written.sha256 == Digest.of(data, .sha256))
        #expect(try await fs.stat(path("new"), followSymlinks: true).size == 5)
        await #expect(throws: VFSError.unsupported(operation: "openRead")) {
            try await fs.openRead(path("new"), offset: 0)
        }
        await #expect(throws: VFSError.alreadyExists(try path("new"))) {
            try await fs.openWrite(path("new"), options: WriteOptions(mode: .create))
        }
        await #expect(throws: VFSError.alreadyExists(try path("big"))) {
            try await fs.openWrite(path("big"), options: WriteOptions(mode: .create))
        }
        let truncating = try await fs.openWrite(path("big"), options: WriteOptions(mode: .truncate))
        await truncating.abort()
        #expect(await fs.written(try path("big")) == nil)
        #expect(try await fs.stat(path("big"), followSymlinks: true).size == 10)
    }

    @Test func fiveGiBReadDependsOnlyOnSeedAndOffset() async throws {
        // Two readers with different chunk sizes, compared directly: a hash would be slow without CryptoKit.
        let large = try await synthetic().openRead(path("big"), offset: 0)
        let small = try await synthetic().openRead(path("big"), offset: 0)
        var count: UInt64 = 0
        while let expected = try await large.read(upTo: 3 * mebibyte + 7) {
            var data = Data()
            while data.count < expected.count,
                let part = try await small.read(upTo: min(mebibyte, expected.count - data.count))
            {
                data.append(part)
            }
            try #require(data == expected, "the readers differ after \(count) bytes")
            count += UInt64(expected.count)
        }
        #expect(count == big)
        #expect(try await small.read(upTo: 1) == nil)
        await large.close()
        await small.close()

        for offset: UInt64 in [0, 1, 65_535, 1 << 30, (1 << 32) - 3, 1 << 32, (1 << 32) + 12_345, big - 200_000] {
            let expected = try await read(synthetic(), at: offset, count: 200_000, chunk: 200_000)
            #expect(expected.count == 200_000)
            #expect(try await read(synthetic(), at: offset, count: 200_000, chunk: 4_099) == expected)
            #expect(try await read(synthetic(seed: 2), at: offset, count: 200_000, chunk: 200_000) != expected)
        }
        #expect(try await read(synthetic(), at: big - 5, count: 100, chunk: 100).count == 5)
        #expect(try await read(synthetic(), at: big + 5, count: 100, chunk: 100).isEmpty)
    }

    /// An exit test, so that suites running in parallel do not add to the memory that is measured.
    @Test func fiveGiBWriteStaysSmallInMemory() async {
        // The output of an exit test is discarded unless it is observed, and the measured figure is worth seeing.
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let limit = 16 * 1024 * 1024
            let chunk = 1 << 20
            let total = writeSize
            let fs = SyntheticFileSystem(files: [:], seed: 1)
            let content = SeededContent(seed: 2)
            let target = try VFSPath(components: [FileName(raw: Data("out".utf8))])
            let sink = try await fs.openWrite(target, options: WriteOptions(mode: .create))
            var expected = Digest(.sha256)
            var offset: UInt64 = 0
            var baseline = 0
            var peak = 0
            while offset < total {
                let data = content.bytes(at: offset, count: chunk)
                // Both hash the data, so they do it at the same time.
                async let write: Void = sink.write(data)
                expected.update(data)
                try await write
                offset += UInt64(chunk)
                // The first 8 MiB warm up the allocator and the hashes.
                if offset == 8 << 20 { baseline = residentMemory() }
                if offset > 8 << 20 { peak = max(peak, residentMemory()) }
            }
            try await sink.finish()
            let written = await fs.written(target)
            let report = "SyntheticFileSystem write of \(total) bytes: resident memory grew by \(peak - baseline) bytes"
            print(report)
            if peak - baseline >= limit || written?.byteCount != total || written?.sha256 != expected.finalize() {
                // An issue reaches the parent although the output of a failed exit test does not.
                Issue.record("\(report), \(written?.byteCount ?? 0) bytes counted")
                exit(1)
            }
        }
        if let result {
            print(String(decoding: result.standardOutputContent, as: UTF8.self), terminator: "")
        }
    }
}
