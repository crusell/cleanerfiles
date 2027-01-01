import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

private let size: UInt64 = 64 << 20
private let killedAfter: UInt64 = 20 << 20
private let limit = Duration.seconds(60)

/// testing.md section 9: an engine that is killed in the middle of an upload to `sshd-main`, and the next one on its
/// journal. The first is a process of its own. It is in this target for the reason given at
/// `Integration_Transfer_SFTPToS3`.
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .timeLimit(.minutes(3)), .serverEvidence("sshd-main"))
struct Integration_Transfer_CrashRecovery {
    @Test func theNextEngineFinishesTheUploadOfAKilledOne() async throws {
        let (remoteID, name) = (UUID(), "crash-\(UUID().uuidString)")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        // Short, because the limit for the path of a socket is 104 bytes.
        let killedRoot = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        let sftp = try await SFTPSide.open(id: .connection(remoteID))
        try await withCleanup {
            let folder = try sftp.scratch(name)
            try await withCleanup {
                try await sftp.files.createDirectory(folder)
                await #expect(processExitsWith: .signal(SIGKILL)) {
                    [
                        remoteID = remoteID as UUID, name = name as String, path = directory.path as String,
                        killedRoot = killedRoot as String
                    ] in
                    let sftp = try await SFTPSide.open(id: .connection(remoteID), root: killedRoot)
                    try await Self.uploadUntilKilled(to: sftp, name, journal: URL(filePath: path))
                }
                // The `ssh` of the killed engine ends by itself.
                try await waitUntil { (try? await runningProcesses(under: killedRoot).isEmpty) == true }
                try await finish(on: sftp, folder, journal: directory)
            } cleanup: {
                try? FileManager.default.removeItem(at: directory)
                try? FileManager.default.removeItem(atPath: killedRoot)
                try await sftp.files.removeTree(folder)
            }
        } cleanup: {
            try await sftp.close()
        }
    }

    /// In the child. Returns only if something is wrong, and then the child ends with another status.
    private static func uploadUntilKilled(to sftp: SFTPSide, _ name: String, journal: URL) async throws {
        let remote = sftp.side
        let killing = TransferSide(files: remote.files, status: remote.status) {
            let session = try await remote.open()
            return TransferSession(
                fileSystem: FaultyFileSystem(
                    session.fileSystem, faults: [.hook(.write, atBytes: killedAfter) { kill(getpid(), SIGKILL) }]),
                close: session.close)
        }
        let source = try await Source()
        try await Transfers.open(journal: journal, sides: [source.side, killing]).run(
            JobSpec(
                operation: .copy(
                    sources: [SourceRef(location: Location(fileSystem: source.files.id, path: source.file))],
                    destinationDirectory: Location(fileSystem: sftp.files.id, path: try sftp.scratch(name)))))
    }

    /// A new engine finishes what the killed one has left.
    private func finish(on sftp: SFTPSide, _ folder: VFSPath, journal: URL) async throws {
        let left = try await sftp.files.entries(folder)
        #expect(left.map(\.name.display) == [".file.cfmpart"])
        let partial = try #require(left.first?.size)
        // What was on its way to the server at the kill is lost.
        #expect(partial > 0 && partial <= killedAfter + UInt64(ItemCopy.chunkSize))

        let source = try await Source()
        let transfers = try await Transfers.open(journal: journal, sides: [source.side, sftp.side])
        try await withCleanup {
            let job = try #require(try await transfers.jobs().first)
            #expect(try await transfers.end(of: job.id, within: limit) == .completed)
            let jobs = try await transfers.jobs()
            #expect(jobs.map(\.state) == [.completed])
            #expect(jobs.first?.counters.itemsTotal == 1)
            #expect(jobs.first?.counters.itemsDone == 1)
            #expect(jobs.first?.counters.bytesDone == size)
        } cleanup: {
            _ = await transfers.end()
        }

        let offsets = source.recorded.calls(.openRead).map(\.offset)
        print("Integration_Transfer_CrashRecovery: \(partial) bytes were there, source read from \(offsets)")
        // Not from the end of the partial file: after a crash nothing tells whether the server lacks a part in the middle
        // (transfers.md section 7.2, check 4).
        #expect(offsets == [0])
        #expect(try await sftp.files.entries(folder).map(\.name.display) == ["file"])
        let isSame = try await sftp.files.readAll(folder.appending("file")) == Source.content
        #expect(isSame)
    }
}

/// The same file for both engines. It has a date, without which no copy is resumed.
private struct Source {
    static var content: Data { SeededContent(seed: 1).bytes(at: 0, count: Int(size)) }

    let files = InMemoryFileSystem()
    let file: VFSPath
    let recorded: RecordingFileSystem

    init() async throws {
        file = try VFSPath.root.appending("file")
        recorded = RecordingFileSystem(files)
        let date = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await files.writeFile(file, Self.content, options: WriteOptions(mode: .create, modified: date))
    }

    var side: TransferSide {
        TransferSide(
            files: recorded,
            status: SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) { [recorded] in TransferSession(fileSystem: recorded) {} }
    }
}
