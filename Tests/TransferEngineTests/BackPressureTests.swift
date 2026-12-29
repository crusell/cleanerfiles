import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

private let mebibyte = 1 << 20

/// The size of the copied file. Without CryptoKit the hashes are pure Swift, which would take hours for 5 GiB in a debug
/// build; bytes that were kept in memory would still show above the limit.
#if canImport(CryptoKit)
    private let copySize: UInt64 = 5 << 30
#else
    private let copySize: UInt64 = 128 << 20
#endif

/// Resident memory at the writes of one copy.
private final class MemorySamples: Sendable {
    /// The first writes warm up the allocator and the hashes; the baseline is taken after them.
    private let writesBeforeBaseline: Int
    private let state = Mutex((writes: 0, baseline: 0, peak: 0))

    init(chunkSize: Int) {
        writesBeforeBaseline = 8 * mebibyte / chunkSize
    }

    /// Call at each write, before it.
    func sample() {
        let memory = residentMemory()
        state.withLock {
            if $0.writes == writesBeforeBaseline { $0.baseline = memory }
            $0.peak = max($0.peak, memory)
            $0.writes += 1
        }
    }

    /// Peak minus baseline.
    var growth: Int { state.withLock { $0.peak - $0.baseline } }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_BackPressure {
    /// An exit test, so that suites running in parallel do not add to the memory that is measured. It is the one test of
    /// the engine that sleeps for real: it measures real memory, and a destination that is slower than the source. It
    /// asserts no time.
    @Test func fiveGiBCopyToASlowDestinationStaysSmallInMemory() async {
        // The output of an exit test is discarded unless it is observed, and the measured figure is worth seeing.
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let limit = 64 * mebibyte
            let chunkSize = ItemCopy.chunkSize
            let name = FileName(raw: Data("big".utf8))
            let path = try VFSPath(components: [name])
            let source = SyntheticFileSystem(files: [name: copySize], seed: 1)
            let destination = SyntheticFileSystem(id: .connection(UUID()), files: [:], seed: 2)
            let samples = MemorySamples(chunkSize: chunkSize)
            let slow = FaultyFileSystem(destination, faults: [.delay(.write, by: .milliseconds(1))]) { duration in
                samples.sample()
                try await Task.sleep(for: duration)
            }

            let item = TransferItem(
                item: JobItem(
                    id: 1, jobID: UUID(), kind: .file, action: .copy,
                    source: Location(fileSystem: source.id, path: path),
                    destination: Location(fileSystem: destination.id, path: path), size: copySize, bytesDone: 0,
                    state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                    wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
            let work = ItemWork(
                item: item, phase: .start,
                spec: JobSpec(
                    operation: .copy(
                        sources: [], destinationDirectory: Location(fileSystem: destination.id, path: .root)),
                    conflictPolicy: .ask),
                source: source, destination: slow, control: RunControl(speedLimit: nil), save: { _ in })
            var failure: (any Error)?
            do {
                _ = try await ItemCopy(work, removesSource: false, chunkSize: chunkSize).run()
            } catch {
                failure = error
            }
            samples.sample()
            let report =
                "ItemCopy of \(copySize) bytes in chunks of \(chunkSize): resident memory grew by \(samples.growth) bytes"
            print(report)

            var expected = Digest(.sha256)
            let reader = try await source.openRead(path, offset: 0)
            while let data = try await reader.read(upTo: mebibyte) {
                expected.update(data)
            }
            await reader.close()
            let written = await destination.written(path)
            if samples.growth >= limit || failure != nil || written?.byteCount != copySize
                || written?.sha256 != expected.finalize()
            {
                // An issue reaches the parent although the output of a failed exit test does not.
                let error = failure.map { "\($0)" } ?? "none"
                Issue.record("\(report), \(written?.byteCount ?? 0) bytes counted, error: \(error)")
                exit(1)
            }
        }
        if let result {
            print(String(decoding: result.standardOutputContent, as: UTF8.self), terminator: "")
        }
    }
}
