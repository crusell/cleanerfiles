import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

/// Copies between `sshd-main` and `sftpgo` with what the engine uses for them: two connections of the pool, the links of
/// the registry, the queue and the data path (transfers.md section 6.1). It is in this target because `TransferEngine`
/// must not import a backend.
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .requires(.sshSFTPGo), .timeLimit(.minutes(5)),
    .serverEvidence("sshd-main", "sftpgo"))
struct Integration_Transfer_RemoteToRemote {
    @Test func aTreeIsTheSameAfterTheWayThereAndBack() async throws {
        try await withSFTPPool(to: [.sshMain, .sshSFTPGo]) { test in
            let (main, other) = (test.remoteIDs[0], test.remoteIDs[1])
            let source = try await makeTree("tree", on: main, test)
            let original = try await snapshot(source, test)
            #expect(original.count == 22)

            let there = try await test.run(Self.copy([source], to: other, test), within: .seconds(60))
            expectFullUse(there, limit: test.spec.maxTransferSessions, items: original.count + 1, "there")
            let copied = Location(fileSystem: other, path: try test.remoteFolder(other).appending("tree"))
            #expect(try await snapshot(copied, test) == original)

            try await test.remote().removeTree(source.path)
            let back = try await test.run(Self.copy([copied], to: main, test), within: .seconds(60))
            expectFullUse(back, limit: test.spec.maxTransferSessions, items: original.count + 1, "back")
            #expect(try await snapshot(source, test) == original)
        }
    }

    /// Each job needs a session of the connection that the other one reads from, and both connections are full.
    @Test func twoJobsInOppositeDirectionsDoNotWaitForEachOther() async throws {
        try await withSFTPPool(to: [.sshMain, .sshSFTPGo]) { test in
            let (main, other) = (test.remoteIDs[0], test.remoteIDs[1])
            let first = try await makeTree("first", on: main, test)
            let second = try await makeTree("second", on: other, test)
            let originals = [try await snapshot(first, test), try await snapshot(second, test)]

            let result = try await test.run(
                Self.copy([first], to: other, test), Self.copy([second], to: main, test), within: .seconds(60))
            expectFullUse(result, limit: test.spec.maxTransferSessions, items: originals[0].count + 1, "both")
            for (original, (place, name)) in zip(originals, [(other, "first"), (main, "second")]) {
                let copied = Location(fileSystem: place, path: try test.remoteFolder(place).appending(name))
                #expect(try await snapshot(copied, test) == original, "\(name)")
            }
        }
    }

    /// testing.md section 9. The source is hundreds of times faster than the destination, and what the engine would read
    /// ahead of it would be in its memory. An exit test, so that nothing else adds to what is measured.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CFM_TEST_NIGHTLY"] == "1"))
    func aSlowDestinationDoesNotFillTheMemory() async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        try await withCleanup {
            let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
                try await withSFTPPool(to: [.sshMain, .sshSFTPGo]) { test in
                    let (main, other) = (test.remoteIDs[0], test.remoteIDs[1])
                    let (files, folder) = (try await test.remote(), try test.remoteFolder())
                    try await TreeBuilder.build(
                        (0..<4).map { TreeNode("\($0)", .file(size: 64 << 20, seed: 1)) }, in: folder, on: files)
                    let toxiproxy = try #require(Toxiproxy.current)
                    try await toxiproxy.add(.bandwidth(kilobytesPerSecond: 512, .upstream), to: "sftpgo")

                    let sources = try (0..<4).map { Location(fileSystem: main, path: try folder.appending("\($0)")) }
                    let id = try await test.submit(Self.copy(sources, to: other, test))
                    let baseline = residentMemory()
                    var peak = baseline
                    let end = ContinuousClock.now + .seconds(60)
                    while ContinuousClock.now < end {
                        try await Task.sleep(for: .milliseconds(100))
                        peak = max(peak, residentMemory())
                    }
                    let job = try await test.job(id)
                    let partial = try await test.remote(other).entries(test.remoteFolder(other))
                    let arrived = partial.reduce(0) { $0 + ($1.size ?? 0) }
                    // For the clean-up.
                    try await toxiproxy.reset()
                    let growth = peak - baseline
                    print(
                        "Integration_Transfer_RemoteToRemote: \(arrived >> 20) MiB arrived in 60 s, resident memory "
                            + "\(baseline >> 20) MiB, grew by \(growth >> 20) MiB")
                    #expect(job.state == .running)
                    // So the limit held, and the transfer went on under it. The listing waited behind the data.
                    #expect((16 << 20..<64 << 20).contains(arrived))
                    #expect(growth < 64 << 20)
                }
            }
            if let result { print(String(decoding: result.standardOutputContent, as: UTF8.self), terminator: "") }
        } cleanup: {
            // Also when the process of the exit test was cut off.
            try await toxiproxy.reset()
        }
    }

    private static func copy(
        _ sources: [Location], to target: FileSystemID, _ test: SFTPPoolHarness
    ) throws -> JobSpec.Operation {
        .copy(
            sources: sources.map { SourceRef(location: $0) },
            destinationDirectory: Location(fileSystem: target, path: try test.remoteFolder(target)))
    }

    /// The tree of the other transfer suites and 12 files that are large enough to be copied side by side.
    private func makeTree(_ name: String, on place: FileSystemID, _ test: SFTPPoolHarness) async throws -> Location {
        let files = try await test.remote(place)
        let tree = try test.remoteFolder(place).appending(name)
        try await files.makeTransferTree(tree)
        try await files.createDirectory(tree.appending("large files"))
        let date = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await TreeBuilder.build(
            (0..<12).map { TreeNode("\($0)", .file(size: 4 << 20, seed: $0), modified: date) },
            in: tree.appending("large files"), on: files)
        return Location(fileSystem: place, path: tree)
    }

    private func snapshot(_ tree: Location, _ test: SFTPPoolHarness) async throws -> [String: Item] {
        let files = try await test.remote(tree.fileSystem)
        var items: [String: Item] = [:]
        for (name, found) in try await files.entries(below: tree.path) {
            var item = Item(kind: found.entry.kind, modifiedSecond: found.entry.modified?.seconds)
            if item.kind != .directory {
                var digest = Digest(.sha256)
                digest.update(try await files.readAll(found.path))
                item.digest = digest.finalize()
            }
            items[name] = item
        }
        return items
    }

    private struct Item: Equatable {
        let kind: Entry.Kind
        let modifiedSecond: Int64?
        var digest: Data?
    }

    private func expectFullUse(_ result: SFTPPoolHarness.Result, limit: Int, items: Int, _ name: String) {
        print(
            "Integration_Transfer_RemoteToRemote: \(name): \(result.duration), at most \(result.uses.map(\.peak)) "
                + "transfer sessions")
        for job in result.jobs {
            #expect(job.state == .completed, "\(name)")
            #expect(job.counters.itemsDone == items, "\(name)")
            #expect(job.counters.itemsFailed == 0, "\(name)")
            #expect(job.summary == JobSummary(warned: 0, frequentErrors: [], warnings: []), "\(name)")
        }
        for use in result.uses {
            #expect(use.peak == limit, "\(name)")
            // The server has refused none, and no connection was lost.
            #expect(use.slots.allSatisfy { $0 == limit }, "\(name)")
            #expect(use.states == [.connecting, .connected], "\(name)")
        }
    }
}
