import EngineProtocol
import Foundation
import SyncEngine
import TestSupport
import Testing

/// Target P12 of transfers.md section 21 without the disk.
@Suite(.tags(.unit), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Sync_Compare {
    @Test("Two trees of 100,000 files in memory are compared within 1 s", .timeLimit(.minutes(5)))
    func compareTrees() async throws {
        let left = try await manyFiles(directories: 1_000, files: 100)
        let right = try await manyFiles(directories: 1_000, files: 100)
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let result = try await compare(left, right)
            times.append(ContinuousClock.now - start)
            #expect(result.plan.counts == SyncPlan.Counts(identical: 101_000))
        }
        times.sort()
        print("Perf_Sync_Compare: median \(times[2]), max \(times[4]), 5 runs")
        #if os(macOS)
            try writePerfResults(["compare.median_ms": times[2] / .milliseconds(1)], of: "Perf_Sync_Compare")
        #endif
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(times[2] <= .seconds(1))
        }
    }
}
