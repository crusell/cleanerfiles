import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

private let smallFiles = 2_000
private let largeSize: UInt64 = 256 << 20
/// What the test itself holds of the content of a file at a time.
private let pieceSize = 1 << 20

/// Copies and moves between a local folder and `sshd-main` with what the engine uses for them: the pool, the link of the
/// registry, the queue, the data path and the local file system (transfers.md sections 4.1 and 11). It is in this target
/// because `TransferEngine` must not import a backend.
@Suite(.serialized, .tags(.ssh), .requires(.sshMain), .timeLimit(.minutes(10)))
struct Integration_Transfer_LocalToSFTP {
    @Test func aTreeIsTheSameAfterTheWayThereAndBack() async throws {
        try await withSFTPPool { test in
            let folders = try await makeLargeTree(in: test.source)
            let (original, results) = try await goThereAndBack(test, within: .seconds(240)) {
                .copy(sources: $0, destinationDirectory: $1)
            }
            #expect(original.count == folders + smallFiles + 1)
            for (direction, result) in results {
                let limit = test.spec.maxTransferSessions
                // At least two, or nothing ran side by side and the limit says nothing.
                #expect((2...limit).contains(result.peak), "\(direction)")
                #expect(result.job.counters.itemsDone == original.count, "\(direction)")
            }
            // The copies have not touched it.
            expectSame(try await snapshot(test.source, in: test.local), original, "source")
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("Integration_Transfer_LocalToSFTP: peak memory \(usage.ru_maxrss >> 20) MiB")
    }

    @Test func aMovedTreeIsGoneFromWhereItWas() async throws {
        try await withSFTPPool { test in
            try await test.local.makeTransferTree(test.source.appending("tree"))
            _ = try await goThereAndBack(test, within: .seconds(60)) { .move(sources: $0, destinationDirectory: $1) }
            #expect(try await test.local.entries(test.source) == [])
            #expect(try await test.remote().entries(test.remoteFolder()) == [])
        }
    }

    /// Transfers the only entry of `source` to the server, and what came there to `back`. Compares the three. Returns
    /// what was there at first, and what each direction has seen.
    private func goThereAndBack(
        _ test: SFTPPoolHarness, within limit: Duration,
        _ operation: ([SourceRef], Location) -> JobSpec.Operation
    ) async throws -> (original: [String: Item], results: [(String, SFTPPoolHarness.Result)]) {
        try await setDates(below: test.source, in: test.local)
        let original = try await snapshot(test.source, in: test.local)

        func transfer(
            _ direction: String, _ from: Location, _ target: Location
        ) async throws -> (String, SFTPPoolHarness.Result) {
            let source = Location(fileSystem: from.fileSystem, path: try from.path.appending("tree"))
            let result = try await test.run(operation([SourceRef(location: source)], target), within: limit)
            let job = result.job
            print(
                "Integration_Transfer_LocalToSFTP: \(job.counters.itemsDone) items, \(direction): \(result.duration), "
                    + "at most \(result.peak) transfer sessions, slots \(result.slots.map { $0 ?? -1 })")
            #expect(job.state == .completed, "\(direction)")
            #expect(job.counters.itemsFailed == 0, "\(direction)")
            #expect(job.counters.itemsSkipped == 0, "\(direction)")
            #expect(job.summary == JobSummary(warned: 0, frequentErrors: [], warnings: []), "\(direction)")
            // No session was lost, and the server has refused none.
            #expect(result.states == [.connecting, .connected], "\(direction)")
            #expect(result.slots.allSatisfy { $0 == test.spec.maxTransferSessions }, "\(direction)")
            #expect(result.peak <= test.spec.maxTransferSessions, "\(direction)")
            return (direction, result)
        }

        let (local, remote, back) = try (
            Location(fileSystem: .local, path: test.source),
            Location(fileSystem: test.remoteID, path: test.remoteFolder()),
            Location(fileSystem: .local, path: test.back)
        )
        let upload = try await transfer("upload", local, remote)
        expectSame(
            try await snapshot(remote.path, in: test.remote(), hashing: false),
            original.mapValues { $0.withoutDigest }, "server")
        let download = try await transfer("download", remote, back)
        expectSame(try await snapshot(back.path, in: test.local), original, "back")
        return (original, [upload, download])
    }
}

// MARK: The trees

/// `tree` with 20 folders, `smallFiles` files of up to 6 KB in them, one of which is empty, and a large file. Returns the
/// number of folders, `tree` included.
private func makeLargeTree(in parent: VFSPath) async throws -> Int {
    let tree = DiskFileSystem.filePath(parent) + "/tree"
    let folders = (0..<20).map { $0 < 10 ? "\(tree)/folder \($0)" : "\(tree)/folder \($0 - 10)/inner" }
    for folder in folders {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    for index in 0..<smallFiles {
        let name = index == 1 ? "r\u{E4}ksm\u{F6}rg\u{E5}s \u{1F990}.txt" : "file-\(index).txt"
        let content = SeededContent(seed: UInt64(index)).bytes(at: 0, count: index * 37 % 6_000)
        try content.write(to: URL(filePath: "\(folders[index % folders.count])/\(name)"))
    }

    let large = "\(tree)/large.bin"
    try Data().write(to: URL(filePath: large))
    let handle = try FileHandle(forWritingTo: URL(filePath: large))
    defer { try? handle.close() }
    let content = SeededContent(seed: 21)
    for offset in stride(from: 0, to: largeSize, by: pieceSize) {
        try autoreleasepool { try handle.write(contentsOf: content.bytes(at: offset, count: pieceSize)) }
    }
    return folders.count + 1
}

/// Another date in the past for each entry, with a part of a second, which SFTP does not keep.
private func setDates(below folder: VFSPath, in files: any FileSystem) async throws {
    for (index, entry) in try await files.entries(below: folder).values.enumerated() {
        let date = Timestamp(
            seconds: 1_500_000_000 + Int64(index) * 3_601, nanoseconds: 750_000_000, precision: .nanosecond,
            zoneKnown: true)
        try await files.setAttributes(entry.path, AttributeChanges(modified: date))
    }
}

// MARK: Comparing

private struct Item: Equatable {
    let kind: Entry.Kind
    let size: UInt64?
    /// The precision of SFTP.
    let modifiedSecond: Int64?
    var digest: Data?

    var withoutDigest: Item {
        var item = self
        item.digest = nil
        return item
    }
}

/// Everything below `folder`, by the path below it. Only files have a size and a SHA-256.
private func snapshot(
    _ folder: VFSPath, in files: any FileSystem, hashing: Bool = true
) async throws -> [String: Item] {
    var result: [String: Item] = [:]
    for (name, found) in try await files.entries(below: folder) {
        let isFile = found.entry.kind == .file
        result[name] = Item(
            kind: found.entry.kind, size: isFile ? found.entry.size : nil,
            modifiedSecond: found.entry.modified?.seconds,
            digest: isFile && hashing ? try digest(ofFile: DiskFileSystem.filePath(found.path)) : nil)
    }
    return result
}

/// Not with the file system of the engine, which has read or written the file.
private func digest(ofFile path: String) throws -> Data {
    let handle = try FileHandle(forReadingFrom: URL(filePath: path))
    defer { try? handle.close() }
    var digest = Digest(.sha256)
    while try autoreleasepool(invoking: {
        guard let piece = try handle.read(upToCount: pieceSize), !piece.isEmpty else { return false }
        digest.update(piece)
        return true
    }) {}
    return digest.finalize()
}

/// Names the first differences only, because there can be thousands.
private func expectSame(_ found: [String: Item], _ expected: [String: Item], _ place: String) {
    let different = Set(found.keys).union(expected.keys).filter { found[$0] != expected[$0] }.sorted()
    // Apart, because a failed expectation would print the whole list.
    let isSame = different.isEmpty
    #expect(isSame, "\(place): \(different.count) differ, first \(different.prefix(3))")
    if let first = different.first { #expect(found[first] == expected[first], "\(place): \(first)") }
    let leftovers = found.keys.filter { $0.hasSuffix(".cfmpart") || $0.hasSuffix(".cfmold") }
    #expect(leftovers.isEmpty, "\(place)")
}
