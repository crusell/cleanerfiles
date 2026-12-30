import Foundation
import TestSupport
import Testing

/// `measureTree` through the real engine (docs/transfers.md section 23.1).
@Suite(.needsDebugBundle, .timeLimit(.minutes(2)))
struct XPC_Engine_MeasureTree {
    @Test func aLocalTreeGivesProgressAndThenItsSize() async throws {
        // The first progress comes after the first folder, so the walk still has most of the tree before it.
        let folders = 300
        let filesPerFolder = 5
        try await TransferTrees.withFolder { folder in
            let bytes = try await onDedicatedThread {
                var bytes: UInt64 = 0
                for index in 0..<folders {
                    let path = folder.path + "/folder-\(index)"
                    try TransferTrees.makeFolder(path)
                    for file in 0..<filesPerFolder {
                        let data = Data(repeating: 1, count: index + file)
                        try TransferTrees.write(data, to: path + "/file-\(file)")
                        bytes += UInt64(data.count)
                    }
                }
                return bytes
            }
            let run = try await ProbeRun.run(["measure", "--path", folder.path], in: #require(DebugBundle.url))
            #expect(run.status == 0, "\(run.lines)")

            let sizes = run.lines("size")
            let total = try #require(sizes.last)
            #expect(sizes.count >= 2, "There was no progress before the total")
            #expect(total.bytes == bytes)
            #expect(total.items == folders * (filesPerFolder + 1))
            for (size, next) in zip(sizes, sizes.dropFirst()) {
                #expect(size.bytes ?? .max <= next.bytes ?? 0 && size.items ?? .max <= next.items ?? 0)
            }
            let first = try #require(sizes.first?.items)
            #expect(first < folders * (filesPerFolder + 1), "The first element was already the total")
        }
    }

    /// The tree has 100 batches, one every 50 ms, and the probe stops at the first progress.
    @Test func aCancelledMeasurementStopsInTheEngine() async throws {
        let run = try await ProbeRun.run(["cancel-measure"], in: #require(DebugBundle.url))
        #expect(run.status == 0, "\(run.lines)")
        let line = try #require(run.lines("cancelled").first)
        // The stream ends without the engine. That the engine stops too is shown by the counter only: the readings are
        // 1 s apart, and one batch can be under way at the first.
        let milliseconds = try #require(line.milliseconds)
        #expect(milliseconds < 1_000)
        let counter = try #require(line.counter)
        let later = try #require(line.counterLater)
        print("XPC_Engine_MeasureTree: ended after \(milliseconds) ms, batches \(counter) and 1 s later \(later)")
        #expect(counter >= 1)
        #expect(later - counter <= 1)
        #expect(later < 100)
    }
}
