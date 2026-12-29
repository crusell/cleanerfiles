import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private enum Kind: Sendable, CaseIterable {
    /// The destination fails, and the unfinished copy is under a temporary name.
    case writingTemporary
    /// The destination fails, and its sink publishes on finish and keeps the parts of an interrupted upload, as S3.
    case writingPublishing
    /// The source fails, and the unfinished copy is under a temporary name.
    case readingTemporary

    var capabilities: Capabilities {
        TransferEngineTests.capabilities { $0.sinkPublishesAtomically = self == .writingPublishing }
    }
}

private let chunk = ItemCopy.chunkSize
/// Not larger than a chunk: an aborted upload keeps whole parts only, so a larger part could be written twice to the
/// extent of more than one chunk.
private let partSize = 64 * 1024
private let sizes = [0, 1, chunk, 10 << 20 + 3]
private let content = SeededContent(seed: 1).bytes(at: 0, count: 10 << 20 + 3)
private let digests = Dictionary(uniqueKeysWithValues: sizes.map { ($0, Digest.of(content.prefix($0), .sha256)) })

/// After every chunk boundary, the end included, and at three places inside a chunk of the middle.
private func failurePoints(_ size: Int) -> [Int] {
    let boundaries = Array(stride(from: 0, through: size, by: chunk)) + [size]
    let middle = size / 2 / chunk * chunk
    let inside = [1, chunk / 2, chunk - 1].map { middle + $0 }.filter { $0 < size }
    return Set(boundaries + inside).sorted()
}

/// Resume correctness (testing.md section 9).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ResumeCorrectness {
    /// The failure points run one after the other, so that no more than three large copies are in memory.
    @Test(arguments: sizes, Kind.allCases)
    fileprivate func anInterruptedCopyGoesOnAndIsExact(size: Int, kind: Kind) async throws {
        let source = try await fromAndTo(partSize: partSize)
        try await source.put(content.prefix(size), at: "from/file")
        let (from, to) = (try path("from/file"), try path("to/file"))

        for b in failurePoints(size) {
            let at: Comment = "size \(size), \(kind), failing at \(b)"
            let destination = try await fromAndTo(far, kind.capabilities, partSize: partSize)
            let recordedSource = RecordingFileSystem(source)
            let recorded = RecordingFileSystem(destination)
            var first = ItemCopySetup(source: recordedSource, from, destination: recorded, to)
            if kind == .readingTemporary {
                // Also at the end, on the read that would report it.
                first.source = FaultyFileSystem(
                    recordedSource, faults: [.failRead(afterBytes: UInt64(b), with: .connectionLost)])
            } else {
                // A write at the end never comes, so there `finish` fails.
                let fault: FaultyFileSystem.Fault =
                    b < size
                    ? .failWrite(afterBytes: UInt64(b), with: .connectionLost)
                    : .failCall(.finish, number: 1, with: .connectionLost)
                first.destination = FaultyFileSystem(recorded, faults: [fault])
            }
            await #expect(throws: VFSError.connectionLost, at) { _ = try await first.run() }
            let reads = recordedSource.calls(.openRead).count
            let writes = recorded.calls(.openWrite).count

            var second = first.again()
            second.source = recordedSource
            second.destination = recorded
            _ = try await second.run()

            // What the first run has left: all of it, or the whole parts.
            let n = kind == .writingPublishing ? b / partSize * partSize : b
            let mode: WriteOptions.Mode = n > 0 ? .resume(at: UInt64(n)) : .create
            #expect(recorded.calls(.openWrite).dropFirst(writes).map(\.mode) == [mode], at)
            #expect(recordedSource.calls(.openRead).dropFirst(reads).map(\.offset) == [UInt64(n)], at)
            #expect(try await destination.checksum(to, algorithm: .sha256) == digests[size], at)
            #expect(try await destination.stat(to, followSymlinks: false).size == UInt64(size), at)
            #expect(try await destination.names(in: "to") == ["file"], at)
            #expect(try await destination.resumableWriteOffset(to) == nil, at)
            #expect(recorded.bytesWritten == UInt64(size + b - n), at)
            #expect(recorded.bytesWritten <= UInt64(size + chunk), at)
            #expect(recordedSource.openStreams == 0 && recorded.openStreams == 0, at)
        }
    }
}
