import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SCPBackend
@testable import TransferEngine

let proxy = "sshd-nosftp"
let mebibyte = 1 << 20

/// Of `testing.md` section 8.1. A fault test must not wait for the limits of the app.
let faultLimits = {
    var limits = SCPTimeLimits()
    (limits.reply, limits.dataStall) = (FaultTimeouts.reply, FaultTimeouts.dataStall)
    (limits.slowReply, limits.lastAnswer) = (FaultTimeouts.reply, FaultTimeouts.reply)
    return limits
}()

func inMemory(_ name: String) throws -> VFSPath { try VFSPath.root.appending(name) }

func addToxic(_ toxic: Toxic) async throws { try await #require(Toxiproxy.current).add(toxic, to: proxy) }

func removeFaults() async throws { try await Toxiproxy.current?.reset() }

/// A new folder on `sshd-nosftp`. It is removed in the end, when the faults are gone.
func withFaultFolder(_ body: (_ folder: VFSPath) async throws -> Void) async throws {
    let made = Recorder<VFSPath>()
    try await withSCPFileSystem(on: .sshNoSFTP) { files in
        let folder = try files.home.appending("scratch").appending("fault-\(UUID().uuidString)")
        try await files.createDirectory(folder)
        made.append(folder)
    }
    let folder = try #require(made.values.first)
    try await withCleanup {
        try await body(folder)
    } cleanup: {
        try await removeFaults()
        try await withSCPFileSystem(on: .sshNoSFTP) { try await $0.removeTree(folder) }
    }
}

/// One copy of `f` by the real transfer queue, between memory and a folder of `sshd-nosftp`. Each transfer session has a
/// login of its own, so the retry after a fault is also a reconnection.
struct FaultedCopy {
    let memory = InMemoryFileSystem()
    let folder: VFSPath
    /// When the first run has read this much of its source.
    let bytes: UInt64
    let fault: @Sendable () async throws -> Void
    /// Of each transfer session, as it was opened: the names at the destination.
    let names = Recorder<[String]>()
    /// What the transfer sessions have opened on the server.
    let calls = Recorder<RecordingFileSystem.Call>()

    /// Copies from the root of the memory to the folder, or the other way, until the job ends.
    func run(upload: Bool) async throws -> JobState {
        let id = FileSystemID.connection(UUID())
        let ends = Recorder<Job>()
        let browsing = try await SCPTestConnection.open(to: .sshNoSFTP)
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        try await withCleanup {
            let sessions = Sessions(
                copy: self, id: id, upload: upload, browsing: try await browsing.openFileSystem(id: id))
            let queue = TransferQueue(
                journal: try Journal(directory: journal, engineBuild: "1"), sessions: sessions,
                settings: EngineSettings(), clock: .system, performer: DataPath(),
                retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) }),
                onJobChange: { if $0.state.isTerminal || $0.state == .paused { ends.append($0) } })
            try await withCleanup {
                let (near, far) = (
                    Location(fileSystem: memory.id, path: .root), Location(fileSystem: id, path: folder)
                )
                let (source, target) = upload ? (near, far) : (far, near)
                let file = Location(fileSystem: source.fileSystem, path: try source.path.appending("f"))
                try await queue.submit(
                    JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: target)))
                try await withDeadline(.seconds(60)) {
                    while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                }
            } cleanup: {
                _ = await queue.endInOrder()
                await queue.waitUntilStopped()
            }
        } cleanup: {
            try await browsing.close()
        }
        return try #require(ends.values.first).state
    }

    private struct Sessions: SessionProvider {
        let copy: FaultedCopy
        let id: FileSystemID
        let upload: Bool
        let browsing: SCPFileSystem

        func status(of fileSystem: FileSystemID) -> SessionStatus {
            let isMemory = fileSystem == copy.memory.id
            return SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: isMemory, canResumeWrite: isMemory,
                canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) -> any FileSystem {
            fileSystem == copy.memory.id ? copy.memory : browsing
        }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            let hook = FaultyFileSystem.Fault.hook(.read, atBytes: copy.bytes) { [copy] in
                guard copy.names.values.count == 1 else { return }
                do { try await copy.fault() } catch { Issue.record(error) }
            }
            if fileSystem == copy.memory.id {
                return TransferSession(fileSystem: FaultyFileSystem(copy.memory, faults: upload ? [hook] : [])) {}
            }
            try await removeFaults()
            let connection = try await SCPTestConnection.open(to: .sshNoSFTP)
            let files = try await connection.openFileSystem(id: id, limits: faultLimits)
            let there: any FileSystem = upload ? files : copy.memory
            copy.names.append(
                try await there.entries(upload ? copy.folder : .root).map(\.name.display))
            var recorded = RecordingFileSystem(files)
            recorded.before = { [calls = copy.calls] in
                if [.openRead, .openWrite].contains($0.operation) { calls.append($0) }
            }
            return TransferSession(fileSystem: FaultyFileSystem(recorded, faults: upload ? [] : [hook])) {
                do { try await connection.close() } catch { Issue.record(error) }
            }
        }
    }
}
