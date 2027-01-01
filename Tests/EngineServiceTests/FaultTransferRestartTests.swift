import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

/// F11 of `testing.md` section 8.2: `sshd-main` restarts in the middle of a tree. With the pool and the queue of the
/// engine, and in this target for the reason given at `Integration_Transfer_LocalToSFTP`.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_Transfer_ServerRestart {
    private static let largeSize = 64 << 20

    @Test(arguments: [true, false]) func theTreeIsCompleteAndNothingFailed(upload: Bool) async throws {
        let restarts = Recorder<Void>()
        let streams = Recorder<UInt64>()
        let wrap: @Sendable (any FileSystem) -> any FileSystem = { local in
            var recorded = RecordingFileSystem(local)
            recorded.before = { call in
                if let offset = call.offset, call.paths.first?.components.last?.display == "large" {
                    streams.append(offset)
                }
                if case .resume(let offset) = call.mode { streams.append(offset) }
            }
            return FaultyFileSystem(
                recorded,
                faults: [
                    .hook(upload ? .read : .write, atBytes: UInt64(Self.largeSize / 2)) {
                        // The rest of the file is as long.
                        guard restarts.values.isEmpty else { return }
                        restarts.append(())
                        do { try await ComposeStack().restart("sshd-main") } catch { Issue.record(error) }
                    }
                ])
        }
        try await withSFTPPool(wrapping: wrap) { test in
            let (source, target) =
                try upload
                ? (test.source, test.remoteFolder()) : (test.remoteFolder(), test.back)
            let from = upload ? test.local : try await test.remote()
            let tree = try source.appending("tree")
            try await TreeBuilder.build([Self.tree], in: source, on: from)
            // Not read back from the server.
            let memory = InMemoryFileSystem()
            try await TreeBuilder.build([Self.tree], in: .root, on: memory)
            let original = try await memory.contents(below: .root)

            let (sourceID, targetID): (FileSystemID, FileSystemID) =
                upload ? (.local, test.remoteID) : (test.remoteID, .local)
            let result = try await test.run(
                .copy(
                    sources: [SourceRef(location: Location(fileSystem: sourceID, path: tree))],
                    destinationDirectory: Location(fileSystem: targetID, path: target)), within: .seconds(90))

            print("Fault_Transfer_ServerRestart: upload \(upload): \(result.duration), \(result.states)")
            #expect(restarts.values.count == 1)
            #expect(result.job.state == .completed)
            #expect(result.job.counters.itemsDone == original.count)
            #expect(result.job.counters.itemsFailed == 0)
            #expect(result.job.counters.itemsSkipped == 0)
            #expect(result.job.summary == JobSummary(warned: 0, frequentErrors: [], warnings: []))
            #expect(result.states.contains(.reconnecting(attempt: 1)))
            #expect(result.states.last == .connected)
            // The large file went on where it broke.
            #expect(streams.values.contains { $0 > 0 })

            let to = upload ? try await test.remote() : test.local
            let isSame = try await to.contents(below: target) == original
            #expect(isSame)
        }
    }

    /// 20 folders with 20 small files each, and the large file.
    private static let tree = TreeNode(
        "tree",
        .directory(
            [TreeNode("large", .file(size: UInt64(largeSize), seed: 61))]
                + (0..<20).map { number in
                    TreeNode(
                        "folder \(number)",
                        .directory(
                            (0..<20).map { TreeNode("\($0)", .file(size: UInt64($0 * 300), seed: UInt64($0))) }))
                }))
}
