import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private let fileCount = 500_000

/// Built once: each file system shares it.
private let manyFiles = Dictionary(
    uniqueKeysWithValues: (0..<fileCount).map { (FileName(raw: Data("IMG_\($0)".utf8)), UInt64(4096)) })

/// A hand-over that the clock cares about.
private struct Arrival: Sendable {
    var time: ContinuousClock.Instant
    var hasFile: Bool
    var itemsTotal: Int
    var expansionComplete: Bool
}

/// testing.md section 14. No result file yet: a later roadmap task owns that writer.
///
/// Target P1 of transfers.md section 21 as far as expansion decides it: how soon the scheduler has something to work
/// on. The real first byte is measured once M2-T13 has the data path.
@Suite(.tags(.unit), .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Transfer_FirstByte {
    @Test("The first file of 500,000 is handed over within 200 ms of submit")
    func firstFile() async throws {
        let source = SyntheticFileSystem(id: .connection(UUID()), files: manyFiles, seed: 1)
        let from = Location(fileSystem: source.id, path: .root)
        let to = Location(fileSystem: .local, path: try VFSPath.root.appending("copy"))
        let spec = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: from, newName: FileName(raw: Data("tree".utf8)))],
                destinationDirectory: to))

        var toFirstItem: [Duration] = []
        var toFirstFile: [Duration] = []
        for _ in 0..<5 {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("expansion-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let id = JobID()
            func job() -> TransferJob {
                TransferJob(id: id, spec: spec, queuePosition: 1, groupID: nil, createdAt: Date())
            }
            let (arrivals, arrival) = AsyncStream.makeStream(of: Arrival.self)
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(), isKnown: false, fileSystem: { _ in source },
                onHandOver: { consumer, handOver in
                    guard !handOver.items.isEmpty else { return }
                    let hasFile = handOver.items.contains { $0.item.kind == .file }
                    arrival.yield(
                        Arrival(
                            time: ContinuousClock.now, hasFile: hasFile,
                            itemsTotal: handOver.job.job.counters.itemsTotal,
                            expansionComplete: handOver.job.job.counters.expansionComplete))
                    // At once, so that 500,000 rows are not written five times.
                    if hasFile {
                        arrival.finish()
                        consumer.cancel()
                    }
                })

            let submitted = ContinuousClock.now
            try await consumer.submit(job())
            let task = await consumer.start()
            // A run that ends without a file must not leave the loop below waiting.
            let ended = Task {
                defer { arrival.finish() }
                try await task.value
            }
            var received: [Arrival] = []
            for await next in arrivals { received.append(next) }
            await #expect(throws: CancellationError.self) { try await ended.value }

            let first = try #require(received.first)
            let firstFile = try #require(received.first { $0.hasFile })
            toFirstItem.append(first.time - submitted)
            toFirstFile.append(firstFile.time - submitted)
            #expect(!firstFile.expansionComplete)
            #expect(firstFile.itemsTotal < fileCount)
        }

        let item = toFirstItem.sorted()[2]
        let file = toFirstFile.sorted()[2]
        print("Perf_Transfer_FirstByte: median of 5 runs, \(item) from submit to the first item (the root directory)")
        print("Perf_Transfer_FirstByte: median of 5 runs, \(file) from submit to the first file")
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(file <= .milliseconds(200))
        }
    }
}
