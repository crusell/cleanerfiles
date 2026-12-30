import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_TreeMeasurement {
    /// 15 bytes in 6 items below the root, with a link back to it.
    private static let tree: [TreeNode] = [
        TreeNode("a", .file(size: 3, seed: 1)),
        TreeNode(
            "sub",
            .directory([
                TreeNode("b", .file(size: 5, seed: 2)),
                TreeNode(
                    "deeper",
                    .directory([
                        TreeNode("c", .file(size: 7, seed: 3)),
                        TreeNode("up", .symlink(target: "../..")),
                    ])),
            ])),
    ]
    private static let total = TreeSize(bytes: 15, items: 6, unreadableDirectories: 0)

    @Test func aLocalTreeGivesTheExactSizeAndALinkIsNotFollowed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "measure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The temporary directory is behind a link.
        let real = try #require(realpath(folder.path(percentEncoded: false), nil))
        defer { free(real) }
        var root = VFSPath.root
        for name in String(cString: real).split(separator: "/") { root = try root.appending(String(name)) }
        let local = try BackendRegistry().fileSystem(.local)
        try await TreeBuilder.build(Self.tree, in: root, on: local)

        let size = try await TreeMeasurement().size(of: root, on: local) { _ in }

        #expect(size == Self.total)
    }

    @Test func withATimeThatStandsStillThereIsOneProgressAfterTheFirstBatch() async throws {
        let fileSystem = InMemoryFileSystem(listBatchSize: 1)
        try await TreeBuilder.build(Self.tree, in: .root, on: fileSystem)
        let now = ContinuousClock.now
        let progress = Recorder<TreeSize>()

        let size = try await TreeMeasurement(now: { now }).size(of: .root, on: fileSystem) { progress.append($0) }

        #expect(size == Self.total)
        #expect(progress.values == [TreeSize(bytes: 3, items: 1, unreadableDirectories: 0)])
    }

    @Test func theFirstProgressGoesOutWithTheFirstBatchThatHasEntries() async throws {
        let listing = ListingFileSystem(InMemoryFileSystem(), batches: [[file("a", size: 3)], [file("b", size: 5)]])
        let progress = Recorder<TreeSize>()
        let measuring = Task {
            try await TreeMeasurement(interval: .seconds(3600)).size(of: .root, on: listing) { progress.append($0) }
        }

        listing.releaseEmptyBatch()
        await listing.waitUntilAsked(forBatch: 2)
        #expect(progress.values.isEmpty)

        listing.release()
        await listing.waitUntilAsked(forBatch: 3)
        #expect(progress.values == [TreeSize(bytes: 3, items: 1, unreadableDirectories: 0)])

        listing.release(2)
        #expect(try await measuring.value == TreeSize(bytes: 8, items: 2, unreadableDirectories: 0))
        #expect(progress.values.count == 1)
    }

    @Test func progressComesAtMostOnceInAnIntervalAndNeverFalls() async throws {
        let fileSystem = InMemoryFileSystem(listBatchSize: 1)
        try await TreeBuilder.build(Self.tree, in: .root, on: fileSystem)
        // Each reading of the clock is 100 ms after the one before.
        let time = Mutex(ContinuousClock.now)
        let progress = Recorder<(size: TreeSize, at: ContinuousClock.Instant)>()
        let measurement = TreeMeasurement {
            time.withLock {
                $0 += .milliseconds(100)
                return $0
            }
        }

        let size = try await measurement.size(of: .root, on: fileSystem) { size in
            progress.append((size, time.withLock { $0 }))
        }

        #expect(size == Self.total)
        let values = progress.values
        #expect(values.count > 1)
        for (earlier, later) in zip(values, values.dropFirst()) {
            #expect(later.at - earlier.at >= .milliseconds(250))
            #expect(later.size.bytes >= earlier.size.bytes)
            #expect(later.size.items >= earlier.size.items)
            #expect(later.size != earlier.size)
        }
        #expect(values.allSatisfy { $0.size.bytes <= size.bytes && $0.size.items <= size.items })
    }

    @Test(arguments: [
        ("empty", TreeSize(bytes: 0, items: 0, unreadableDirectories: 0)),
        ("file", TreeSize(bytes: 9, items: 1, unreadableDirectories: 0)),
        ("link", TreeSize(bytes: 0, items: 1, unreadableDirectories: 0)),
    ])
    func anEmptyFolderAFileAndALinkHaveATotalAndNoProgress(name: String, total: TreeSize) async throws {
        let fileSystem = InMemoryFileSystem()
        try await TreeBuilder.build(
            [
                TreeNode("empty", .directory([])),
                TreeNode("file", .file(size: 9, seed: 1)),
                TreeNode("link", .symlink(target: "file")),
            ], in: .root, on: fileSystem)
        let progress = Recorder<TreeSize>()

        let size = try await TreeMeasurement().size(of: try VFSPath.root.appending(name), on: fileSystem) {
            progress.append($0)
        }

        #expect(size == total)
        #expect(progress.values.isEmpty)
    }

    @Test func aDeniedFolderCountsAsUnreadableAndItsSiblingsAreCounted() async throws {
        let fileSystem = InMemoryFileSystem()
        try await TreeBuilder.build(
            [
                TreeNode("denied", .directory([TreeNode("hidden", .file(size: 100, seed: 1))])),
                TreeNode("open", .directory([TreeNode("a", .file(size: 3, seed: 2))])),
                TreeNode("z", .file(size: 5, seed: 3)),
            ], in: .root, on: fileSystem)
        await fileSystem.deny(try VFSPath.root.appending("denied"))

        let size = try await TreeMeasurement().size(of: .root, on: fileSystem) { _ in }

        #expect(size == TreeSize(bytes: 8, items: 4, unreadableDirectories: 1))
    }

    @Test func aDeniedOrMissingRootIsAnError() async throws {
        let fileSystem = InMemoryFileSystem()
        let denied = try VFSPath.root.appending("denied")
        try await fileSystem.createDirectory(denied)
        await fileSystem.deny(denied)
        let missing = try VFSPath.root.appending("missing")

        await #expect(throws: VFSError.permissionDenied(denied)) {
            try await TreeMeasurement().size(of: denied, on: fileSystem) { _ in }
        }
        await #expect(throws: VFSError.notFound(missing)) {
            try await TreeMeasurement().size(of: missing, on: fileSystem) { _ in }
        }
    }

    @Test(arguments: [VFSError.connectionLost, .timedOut, .authenticationFailed(reason: "no")])
    func anErrorOfTheConnectionInTheMiddleIsThrown(error: VFSError) async throws {
        let base = InMemoryFileSystem()
        try await TreeBuilder.build(Self.tree, in: .root, on: base)
        let fileSystem = FaultyFileSystem(base, faults: [.failCall(.list, number: 2, with: error)])

        await #expect(throws: error) {
            try await TreeMeasurement().size(of: .root, on: fileSystem) { _ in }
        }
    }

    @Test func cancellingDuringASlowListingEndsTheCall() async throws {
        let listing = ListingFileSystem(InMemoryFileSystem())
        let measuring = Task { try await TreeMeasurement().size(of: .root, on: listing) { _ in } }
        await listing.waitUntilAsked(forBatch: 1)

        let start = ContinuousClock.now
        measuring.cancel()
        let result = await measuring.result
        let elapsed = ContinuousClock.now - start

        #expect(throws: CancellationError.self) { try result.get() }
        #expect(elapsed < .seconds(1), "\(elapsed)")
    }

    @Test func sizesThatDoNotFitAreClamped() async throws {
        let listing = ListingFileSystem(
            InMemoryFileSystem(), batches: [[file("a", size: .max - 1), file("b", size: .max - 1)]])
        listing.release(2)

        let size = try await TreeMeasurement().size(of: .root, on: listing) { _ in }

        #expect(size == TreeSize(bytes: .max, items: 2, unreadableDirectories: 0))
    }

    private func file(_ name: String, size: UInt64) -> Entry {
        Entry(name: FileName(raw: Data(name.utf8)), kind: .file, size: size, isHidden: false, backendSpecific: [:])
    }
}
