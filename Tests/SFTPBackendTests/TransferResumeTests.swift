import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import SFTPBackend

private let size: UInt64 = 32 << 20
private let chunk = UInt64(ItemCopy.chunkSize)
/// 40%, which is in the middle of a chunk.
private let stopAt = size * 2 / 5
/// Allows for a loaded machine.
private let limit = Duration.seconds(60)

/// A transfer between `sshd-main` and a file system in memory that is stopped at 40% (transfers.md section 7). It is in
/// this target for the reason given at `Integration_Transfer_SFTPToS3`.
@Suite(.serialized, .tags(.ssh), .requires(.sshMain), .timeLimit(.minutes(3)))
struct Integration_Transfer_Resume {
    enum Direction: CaseIterable {
        case upload, download
    }

    @Test(arguments: Direction.allCases) func aPausedTransferGoesOnFromItsPartialFile(_ direction: Direction)
        async throws
    {
        try await withScene(direction) { scene in
            let (id, transfers) = (JobID(), try await scene.open())
            scene.stop.arm { try await transfers.pause(id) }
            try await transfers.submit(scene.copy(), id: id)
            try await transfers.wait(for: .paused, of: id, within: limit)

            try await scene.expectRemainderOnly("pause, \(direction)") {
                try await transfers.resume(id)
                try await transfers.wait(for: .completed, of: id, within: limit)
            }
        }
    }

    @Test(arguments: Direction.allCases) func theNextQueueGoesOnFromThePartialFile(_ direction: Direction) async throws
    {
        try await withScene(direction) { scene in
            let (id, transfers) = (JobID(), try await scene.open())
            let ends = Recorder<Bool>()
            scene.stop.arm {
                // Not awaited here: it waits for the task that this runs in.
                Task { ends.append(await transfers.end()) }
                await transfers.waitUntilStopIsRequested()
            }
            try await transfers.submit(scene.copy(), id: id)
            try await withDeadline(limit) {
                while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            }
            try #require(ends.values == [true], "The queue did not end in order")

            try await scene.expectRemainderOnly("end of the queue, \(direction)") {
                try await scene.open().wait(for: .completed, of: id, within: limit)
            }
        }
    }

    @Test(arguments: Direction.allCases) func aCancelledTransferLeavesTheOlderFile(_ direction: Direction) async throws
    {
        try await withScene(direction) { scene in
            let older = Data("older".utf8)
            try await scene.destination.writeFile(scene.final, older)
            let (id, transfers) = (JobID(), try await scene.open())
            scene.stop.arm { try await transfers.cancel(id) }
            try await transfers.submit(scene.copy(policy: .overwrite), id: id)
            try await transfers.wait(for: .cancelled, of: id, within: limit)

            // It was in the middle of its temporary file, and nothing else was opened.
            let opened = scene.recorded.calls(.openWrite)
            #expect(opened == [.init(operation: .openWrite, paths: [scene.partial], mode: .create)])
            #expect((stopAt...stopAt + chunk).contains(scene.recorded.bytesWritten))
            #expect(try await scene.names() == [scene.final.components.last])
            #expect(try await scene.destination.readAll(scene.final) == older)
        }
    }

    private func withScene(_ direction: Direction, _ body: (Scene) async throws -> Void) async throws {
        let sftp = try await SFTPSide.open()
        try await withCleanup {
            let name = "resume-\(UUID().uuidString)"
            let scratch = try sftp.scratch(name)
            let journal = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            let queues = Recorder<Transfers>()
            try await withCleanup {
                try await sftp.files.createDirectory(scratch)
                try await body(try await Scene(direction, sftp, scratch, journal, queues))
            } cleanup: {
                // After a failure one can still be writing.
                for queue in queues.values { _ = await queue.end() }
                try? FileManager.default.removeItem(at: journal)
                try await sftp.files.removeTree(scratch)
            }
        } cleanup: {
            try await sftp.close()
        }
    }
}

/// What the hook of a stream does. Only once in a test: the stream that goes on reaches the same number of bytes again.
private final class OneStop: Sendable {
    private let action = Mutex<(@Sendable () async throws -> Void)?>(nil)

    func arm(_ body: @escaping @Sendable () async throws -> Void) { action.withLock { $0 = body } }

    func run() async {
        let body = action.withLock { action in
            defer { action = nil }
            return action
        }
        do { try await body?() } catch { Issue.record(error) }
    }
}

/// One file at the source, an empty folder at the destination and what the sessions of the destination have written.
private struct Scene {
    let stop = OneStop()
    let source: any FileSystem
    let destination: any FileSystem
    let recorded: RecordingFileSystem
    /// What the upload has given to its channels. Nil for a download, whose sink in memory takes what it is given.
    let sent: SentBytes?
    let original: VFSPath
    let folder: VFSPath
    let final: VFSPath
    let partial: VFSPath
    private let gaps: SFTPGapRecord
    private let sides: [TransferSide]
    private let journal: URL
    private let queues: Recorder<Transfers>

    init(
        _ direction: Integration_Transfer_Resume.Direction, _ sftp: SFTPSide, _ scratch: VFSPath, _ journal: URL,
        _ queues: Recorder<Transfers>
    ) async throws {
        let memory = InMemoryFileSystem()
        let place = try VFSPath.root.appending("folder")
        try await memory.createDirectory(place)
        let near = TransferSide(
            files: memory,
            // Without both the pause would hold the open stream, and nothing would be resumed.
            status: SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) { TransferSession(fileSystem: memory) {} }
        let sent = direction == .upload ? SentBytes() : nil
        self.sent = sent
        let (from, to) = direction == .upload ? (near, sftp.side(countingInto: sent)) : (sftp.side, near)
        (source, destination) = (from.files, to.files)
        original = try (direction == .upload ? place : scratch).appending("file")
        folder = direction == .upload ? scratch : place
        final = try folder.appending("file")
        partial = try folder.appending(".file.cfmpart")

        let recorded = RecordingFileSystem(to.files)
        let faults = [FaultyFileSystem.Fault.hook(.write, atBytes: stopAt) { [stop] in await stop.run() }]
        self.recorded = recorded
        sides = [
            from,
            TransferSide(files: FaultyFileSystem(recorded, faults: faults), status: to.status) {
                let session = try await to.open()
                let counted = RecordingFileSystem(session.fileSystem, sharingCallsOf: recorded)
                return TransferSession(
                    fileSystem: FaultyFileSystem(counted, faults: faults), close: session.close)
            },
        ]
        gaps = sftp.files.gaps
        (self.journal, self.queues) = (journal, queues)
        // An old date, so that a copy that does not keep it is noticed.
        let date = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await source.writeFile(
            original, SeededContent(seed: 21).bytes(at: 0, count: Int(size)),
            options: WriteOptions(mode: .create, modified: date))
    }

    /// A queue on the journal of the test. An earlier one must have ended.
    func open() async throws -> Transfers {
        let transfers = try await Transfers.open(journal: journal, sides: sides)
        queues.append(transfers)
        return transfers
    }

    func copy(policy: ConflictPolicy = .ask) -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: Location(fileSystem: source.id, path: original))],
                destinationDirectory: Location(fileSystem: destination.id, path: folder)),
            conflictPolicy: policy)
    }

    /// What the destination folder has.
    func names() async throws -> [FileName] { try await destination.entries(folder).map(\.name) }

    /// Call while the transfer is stopped. `goOn` lets it go on and waits for its end.
    func expectRemainderOnly(_ name: String, _ goOn: () async throws -> Void) async throws {
        let (handed, opened) = (recorded.bytesWritten, recorded.calls(.openWrite).count)
        // An SFTP sink takes up to a window of data before it is sent, and `abort` withdraws what was not: only what
        // its channel was given can be sent twice.
        let gone = sent?.count ?? handed
        #expect((stopAt...stopAt + chunk).contains(handed))
        #expect(try await names() == [partial.components.last])
        let isUnproven = gaps.contains(partial)
        let n = try #require(try await destination.stat(partial, followSymlinks: false).size)
        try #require(n > 0 && n < size)

        let duration = try await ContinuousClock().measure { try await goOn() }
        let after = recorded.bytesWritten - handed
        print("\(name): n \(n), handed \(handed), gone \(gone), after \(after), size \(size), resumed in \(duration)")

        let cause =
            isUnproven
            ? "the server had not acknowledged every WRITE when the sink was aborted, so the length of the partial file proved nothing (transfers.md section 7.2, check 4)"
            : "the cause is not a gap in the partial file"
        try #require(
            Array(recorded.calls(.openWrite).dropFirst(opened))
                == [.init(operation: .openWrite, paths: [partial], mode: .resume(at: n))],
            "The item did not simply go on from its partial file: \(cause)")
        #expect(after >= size - n)
        #expect(after <= size - n + chunk)
        if let sent {
            // Also what left for the server, requests included.
            let wire = sent.count - gone
            print("\(name): \(wire) bytes given to the channels after the stop")
            #expect((size - n...size - n + chunk).contains(wire))
        }
        #expect(gone >= n && gone - n <= chunk, "More than a chunk was sent twice")

        #expect(try await names() == [final.components.last])
        // Apart, because a failed expectation would print the content. Not by digest, which is slow in a debug build.
        let isSame = try await source.readAll(original) == destination.readAll(final)
        #expect(isSame)
        let (old, new) = (
            try await source.stat(original, followSymlinks: false),
            try await destination.stat(final, followSymlinks: false)
        )
        #expect(new.size == size)
        #expect(old.modified?.seconds == 1_500_000_000)
        #expect(new.modified?.seconds == old.modified?.seconds)
    }
}
