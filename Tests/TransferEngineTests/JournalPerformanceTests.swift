import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

/// testing.md section 14. No result file yet: a later roadmap task owns that writer.
@Suite(.tags(.unit), .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Transfer_Journal {
    /// Target P6 of transfers.md section 21, in the worst case: each change is a transaction of its own,
    /// in a job for which the user selected every file.
    @Test("The journal takes at least 5,000 item state changes per second")
    func stateChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try Journal(directory: directory, engineBuild: "1")
        let folder = try ["Users", "someone", "Documents", "Projects", "2026", "Photos"]
            .reduce(VFSPath.root) { try $0.appending($1) }
        let place = Location(fileSystem: .connection(UUID()), path: folder)

        let sources = try (0..<10_000).map { index in
            SourceRef(location: Location(fileSystem: place.fileSystem, path: try folder.appending("IMG_\(index).jpg")))
        }

        var rates: [Double] = []
        for _ in 0..<5 {
            var job = TransferJob(
                id: JobID(), spec: JobSpec(operation: .copy(sources: sources, destinationDirectory: place)),
                queuePosition: 1, groupID: nil, createdAt: Date())
            try journal.add(job)
            var items = sources.map { source in
                TransferItem(
                    item: JobItem(
                        id: journal.makeItemID(), jobID: job.job.id, kind: .file, action: .copy,
                        source: source.location, destination: source.location, size: 4096, bytesDone: 0,
                        state: .pending, lastError: nil, conflict: nil,
                        resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
                        warnings: [], previousAttributes: nil))
            }
            for item in items { job.add(item) }
            try journal.save(job, items: items)

            let clock = ContinuousClock()
            let start = clock.now
            for index in items.indices {
                for state in [JobItem.State.running, .done] {
                    try job.update(&items[index]) { $0.state = state }
                    try journal.save(job, items: [items[index]])
                }
            }
            rates.append(Double(items.count * 2) / ((clock.now - start) / .seconds(1)))
        }
        let median = rates.sorted()[2]
        print("Perf_Transfer_Journal: median of 5 runs \(Int(median)) item state changes per second")
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(median >= 5000)
        }
    }
}
