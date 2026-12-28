import AppCore
import Foundation
import TestSupport
import Testing
import VFS

/// testing.md section 14. No result file yet: a later roadmap task owns that writer.
@Suite(.tags(.app), .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_Local_Sorting {
    @Test("Sorting 100,000 entries by name takes at most 300 ms")
    func byName() async {
        let entries = Self.entries(count: 100_000)
        var times: [Duration] = []
        for _ in 0..<5 {
            let clock = ContinuousClock()
            let start = clock.now
            let result = await ListingContents().appending(entries)
            times.append(clock.now - start)
            #expect(result.contents.rows.order.count == entries.count)
        }
        let median = times.sorted()[2]
        print("Perf_Local_Sorting: 100,000 names by name, median of 5 runs \(median)")
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
            #expect(median <= .milliseconds(300))
        }
    }

    /// Unique names in random order: mostly ASCII with numbers, one in eight with diacritics, some folders.
    private static func entries(count: Int) -> [Entry] {
        var generator = SeededGenerator(seed: 14)
        let stems = [
            "IMG_", "img-", "Report ", "report (final) ", "Screenshot 2026-12-28 at ", "notes.", "DSC", "Invoice #",
            "Résumé ", "Årsmöte ",
        ]
        let numbers = Array(0..<count).shuffled(using: &generator)
        return numbers.map { number in
            let ascii = number % 8 != 0
            let stem = stems[Int.random(in: ascii ? 0..<8 : 8..<10, using: &generator)]
            return Entry(
                name: FileName(raw: Data("\(stem)\(number).jpg".utf8)),
                kind: number % 20 == 0 ? .directory : .file, size: UInt64(number), isHidden: false,
                backendSpecific: [:])
        }
    }
}
