import EngineProtocol
import Foundation
import InMemoryFS
import SyncEngine
import TestSupport
import Testing
import VFS

/// Target P12 of transfers.md section 21 without the disk.
@Suite(.tags(.unit), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Sync_Compare {
    @Test(
        "Two trees of 100,000 files in memory are compared within 1 s", .timeLimit(.minutes(5)),
        arguments: [
            ("compare", true, .oneWay, []), ("compare.ignoringCase", false, .oneWay, []),
            ("compare.excluding", true, .oneWay, Exclusions.defaultPatterns),
            ("compare.mirror", true, .mirror, Exclusions.defaultPatterns),
        ] as [(String, Bool, SyncSpec.Mode, [String])])
    func compareTrees(name: String, caseSensitive: Bool, mode: SyncSpec.Mode, exclude: [String]) async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.caseSensitive = caseSensitive
        let left = try await manyFiles(directories: 1_000, files: 100).view(capabilities: capabilities)
        let right = try await manyFiles(directories: 1_000, files: 100)
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            let result = try await compare(left, right, mode, exclude: exclude)
            times.append(ContinuousClock.now - start)
            #expect(result.plan.counts == SyncPlan.Counts(identical: 101_000))
        }
        times.sort()
        print("Perf_Sync_Compare: \(name) median \(times[2]), max \(times[4]), 5 runs")
        #if os(macOS)
            try writePerfResults(["\(name).median_ms": times[2] / .milliseconds(1)], of: "Perf_Sync_Compare")
        #endif
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(times[2] <= .seconds(1))
        }
    }
}
