#if canImport(Darwin)
    import Darwin
    import Foundation
    import LocalFS
    import TestSupport
    import Testing
    import VFS

    /// local-files.md section 13, L-P1 and L-P10. The accepted values are in `Tests/Perf/baseline.json`.
    @Suite(.tags(.localDisk), .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
    struct Perf_Local_Listing {
        private static let count = 100_000

        @Test(
            "A folder of 100,000 files has its first batch within 100 ms, is complete within 2 s and takes 60 MB at most"
        )
        func largeFolder() async throws {
            try await DiskImage.withScratchDirectory { directory in
                // Not smaller: on an APFS volume of 1 GB, `ls -l` too takes 8 s for these files instead of 0.5 s.
                let image = try await DiskImage.create(.apfs, in: directory, size: "20g")
                let folder = try await image.attach() + "/files"
                try Self.fill(folder)
                // Attached again, nothing of the volume is in memory.
                try await image.detach()
                _ = try await image.attach()

                let cold = try await Self.list(folder)
                var runs: [(first: Duration, total: Duration)] = []
                for _ in 0..<5 { runs.append(try await Self.list(folder)) }
                let first = runs.map(\.first).sorted()[2]
                let total = runs.map(\.total).sorted()[2]
                let memory = try await Self.memory(folder)

                print("Perf_Local_Listing: median of 5 runs: first batch \(first), complete \(total)")
                print(
                    "Perf_Local_Listing: after attaching the volume: first batch \(cold.first), complete \(cold.total)")
                print("Perf_Local_Listing: memory \(memory) MB")
                try writePerfResults(
                    [
                        "firstBatch.median_ms": first / .milliseconds(1),
                        "complete.median_ms": total / .milliseconds(1),
                        "cold.firstBatch_ms": cold.first / .milliseconds(1),
                        "cold.complete_ms": cold.total / .milliseconds(1), "memory_MB": memory,
                    ], of: "Perf_Local_Listing")
                if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" {
                    #expect(first <= .milliseconds(100))
                    #expect(total <= .seconds(2))
                    #expect(memory <= 60)
                }
            }
        }

        /// The names of `scripts/make-large-folder`.
        private static func fill(_ folder: String) throws {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            for number in 1...count {
                let file = open("\(folder)/file \(number * 7919 % 1_000_003)-\(number).txt", O_CREAT | O_EXCL, 0o644)
                try #require(file >= 0, "errno \(errno)")
                close(file)
            }
        }

        private static func list(_ folder: String) async throws -> (first: Duration, total: Duration) {
            let path = try DiskFileSystem.path(folder)
            let start = ContinuousClock.now
            var first: Duration?
            var entries: [[Entry]] = []
            for try await batch in LocalFS().list(path) {
                first = first ?? .now - start
                entries.append(batch)
            }
            let total = ContinuousClock.now - start
            #expect(entries.joined().count == count)
            return (try #require(first), total)
        }

        /// In MB, with all entries kept. In a process of its own, because what other tests have freed can still count.
        private static func memory(_ folder: String) async throws -> Double {
            let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
                [folder = folder as String] in
                let before = Perf_Local_Listing.usage().ri_phys_footprint
                _ = try await Perf_Local_Listing.list(folder)
                print("Bytes: \(Perf_Local_Listing.usage().ri_lifetime_max_phys_footprint - before)")
            }
            let output = String(decoding: result?.standardOutputContent ?? [], as: UTF8.self)
            let line = try #require(output.split(separator: "\n").first { $0.hasPrefix("Bytes: ") })
            return try #require(Double(line.dropFirst(7))) / 1_000_000
        }

        private static func usage() -> rusage_info_v4 {
            var usage = rusage_info_v4()
            withUnsafeMutablePointer(to: &usage) { usage in
                usage.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
                }
            }
            return usage
        }
    }
#endif
