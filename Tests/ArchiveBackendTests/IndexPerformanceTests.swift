import Darwin
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// testing.md section 14. No result file yet: a later roadmap task owns that writer.
@Suite(.tags(.unit), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
final class Perf_Archive_Index {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "perf-\(UUID().uuidString)")
    private let isStrict = ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1"

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// 1,024 files of 1 MiB of text, which zstd makes about three times smaller.
    @Test("The index of a tar.zst takes at most 2 s for each gigabyte of data")
    func compressedTar() async throws {
        let text = try Fixtures.data("archives/text-1MiB.zst")
        let archive = try file("data.tar.zst") { append in
            for number in 0..<1024 {
                append(Self.frame(ustar("file-\(number)", content: [], size: 1 << 20)))
                append(text)
            }
            append(Self.frame([UInt8](repeating: 0, count: 1024)))
        }
        let median = try await median { try await self.open(archive, entries: 1024) }
        report("tar.zst, for each gigabyte of data", median, limit: .seconds(2))
    }

    @Test("The index of a zip with 100,000 entries takes at most 1 s")
    func largeZip() async throws {
        let content = [UInt8](repeating: 0x41, count: 5000)
        let archive = try file("large.zip") { append in
            var writer = ZipWriter(append)
            for number in 0..<100_000 {
                writer.add(Array("folder-\(number / 100)/file-\(number).txt".utf8), content: content)
            }
            writer.finish()
        }
        let median = try await median { try await self.open(archive, entries: 1000) }
        report("zip with 100,000 entries", median, limit: .seconds(1))
    }

    @Test("The largest index of a tar.zst takes less than 500 MB of memory, and loads from the cache in at most 1 s")
    func largestTar() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            try await Perf_Archive_Index().measureLargestTar()
        }
        Self.show(result)
    }

    @Test("The largest index of a zip takes less than 500 MB of memory, and loads from the cache in at most 1 s")
    func largestZip() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            try await Perf_Archive_Index().measureLargestZip()
        }
        Self.show(result)
    }

    // In a process of their own, because memory that an earlier test has freed can still count.

    private static func show(_ result: ExitTest.Result?) {
        let output = String(decoding: result?.standardOutputContent ?? [], as: UTF8.self)
        for line in output.split(separator: "\n") where line.hasPrefix("Perf_") { print(line) }
    }

    private func measureLargestTar() async throws {
        let archive = try file("many.tar.zst") { append in
            for folder in 0..<998 {  // The folders count too, and the limit is 1,000,000.
                let headers = (0..<1000).flatMap { ustar("some/folder/with-a-name-\(folder)/and-a-file-\($0).txt") }
                for start in stride(from: 0, to: headers.count, by: 100 * 1024) {
                    append(Self.frame(Array(headers[start..<min(start + 100 * 1024, headers.count)])))
                }
            }
            append(Self.frame([UInt8](repeating: 0, count: 1024)))
        }
        try await measureLargest(archive, "tar.zst with 998,000 files")
    }

    /// libarchive keeps the whole directory of a zip in memory meanwhile.
    private func measureLargestZip() async throws {
        let archive = try file("many.zip") { append in
            var writer = ZipWriter(append)
            for number in 0..<998_000 {
                writer.add(Array("some/folder/with-a-name-\(number / 1000)/and-a-file-\(number % 1000).txt".utf8))
            }
            writer.finish()
        }
        try await measureLargest(archive, "zip with 998,000 files")
    }

    private func measureLargest(_ archive: URL, _ name: String) async throws {
        let cache = IndexCache(directory: folder.appending(path: "cache-\(name)"))
        malloc_zone_pressure_relief(nil, 0)  // What making the archive has left behind.
        let before = Self.footprint
        let isDone = Atomic(false)
        // All the time, because saving the index needs memory too.
        let sampler = Task.detached {
            var peak: UInt64 = 0
            while !isDone.load(ordering: .relaxed) {
                peak = max(peak, Self.footprint)
                usleep(1000)
            }
            return peak
        }
        try await ArchiveIndexer(cache: cache).fill(ArchiveIndex(), from: path(archive.path))
        isDone.store(true, ordering: .relaxed)
        let peak = await sampler.value
        print("Perf_Archive_Index: \(name): \(before >> 20) MB before, at most \(peak >> 20) MB")
        let median = try await median { try await self.open(archive, entries: 1, cache: cache) }
        report("\(name), from the cache", median, limit: .seconds(1))
        if isStrict { #expect(peak < 500 << 20) }
    }

    // MARK: -

    private func open(_ archive: URL, entries: Int, cache: IndexCache? = nil) async throws {
        let index = ArchiveIndex()
        let none = IndexCache(directory: folder.appending(path: UUID().uuidString))
        try await ArchiveIndexer(cache: cache ?? none).fill(index, from: path(archive.path))
        #expect(index.children(of: .root, after: nil, limit: .max)?.count == entries)
    }

    private func median(_ body: () async throws -> Void) async throws -> Duration {
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            try await body()
            times.append(.now - start)
        }
        return times.sorted()[2]
    }

    private func report(_ name: String, _ median: Duration, limit: Duration) {
        print("Perf_Archive_Index: \(name): median of 5 runs \(median.formatted(.units(allowed: [.milliseconds])))")
        if isStrict { #expect(median <= limit) }
    }

    private func file(_ name: String, _ body: (@escaping (Data) -> Void) throws -> Void) throws -> URL {
        let url = folder.appending(path: name)
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try body { data in autoreleasepool { file.write(data) } }
        try file.close()
        return url
    }

    /// A zstd frame with the bytes as they are: magic number, window of 1 MiB, and one last raw block.
    private static func frame(_ bytes: [UInt8]) -> Data {
        Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x50] + little(bytes.count << 3 | 1, 3) + bytes)
    }

    /// The memory of the process, as Activity Monitor counts it.
    private static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { info in
            info.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return info.phys_footprint
    }

    /// A zip64 archive, because more than 65,535 files need one. It is written piece by piece, so that little memory
    /// is left over when the measuring starts.
    private struct ZipWriter {
        private let append: (Data) -> Void
        private var central = Data()
        private var offset = 0
        private var count = 0

        init(_ append: @escaping (Data) -> Void) { self.append = append }

        mutating func add(_ name: [UInt8], content: [UInt8] = []) {
            let extra = ZipEntry.extendedTime(1_500_000_000)
            let fields =
                little(20, 2) + little(0, 4) + little(0x5000_0000 | 0x0001, 4) + little(0, 4)
                + little(content.count, 4) + little(content.count, 4)
                + little(name.count, 2) + little(extra.count, 2)
            let local = little(0x0403_4B50, 4) + fields + name + extra + content
            central.append(contentsOf: little(0x0201_4B50, 4) + little(3 << 8 | 20, 2) + fields + little(0, 6))
            central.append(contentsOf: little(0o100644 << 16, 4) + little(offset, 4) + name + extra)
            append(Data(local))
            offset += local.count
            count += 1
        }

        func finish() {
            append(central)
            let end =
                little(0x0606_4B50, 4) + little(44, 8) + little(45, 2) + little(45, 2) + little(0, 8)
                + little(count, 8) + little(count, 8) + little(central.count, 8) + little(offset, 8)
            let locator = little(0x0706_4B50, 4) + little(0, 4) + little(offset + central.count, 8) + little(1, 4)
            append(
                Data(
                    end + locator + little(0x0605_4B50, 4) + little(0, 4) + [UInt8](repeating: 0xFF, count: 12)
                        + little(0, 2)))
        }
    }
}
