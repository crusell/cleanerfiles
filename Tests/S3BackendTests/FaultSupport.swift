import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import S3Backend

/// Of `testing.md` section 8.1. A fault test must not wait for the limits of the app.
let faultLimits = S3TimeLimits(reply: FaultTimeouts.reply, dataStall: FaultTimeouts.dataStall)

let proxy = "seaweedfs"

/// A file system with short limits, and a new folder in the bucket, which is removed in the end.
func withFaultFolder(_ body: (_ files: S3FileSystem, _ folder: VFSPath) async throws -> Void) async throws {
    let outside = try await connect(.s3Main)
    defer { outside.disconnect() }
    let folder = path("cfmtest/fault-\(UUID().uuidString)")
    try await withCleanup {
        let files = try await connect(.s3Main, limits: faultLimits, sizes: smallParts)
        defer { files.disconnect() }
        try await body(files, folder)
    } cleanup: {
        try await Toxiproxy.current?.reset()
        for upload in try await uploads(outside.client, in: folder) { try await upload.object.abort(upload.id) }
        try await removeObjects(outside.client, in: folder)
    }
}

/// The uploads in parts that have not ended. The app never asks for them (protocols.md section 7.4).
func uploads(_ client: S3Client, in folder: VFSPath) async throws -> [(object: ObjectUploads, id: String)] {
    let place = try #require(Place(folder))
    var request = S3Request(method: "GET", bucket: place.bucket)
    request.query = [("uploads", Data()), ("prefix", place.prefix)]
    let list = try XMLTree(await client.document(request), root: "ListMultipartUploadsResult")
    return try list.all("Upload").map { upload in
        let object = Place(bucket: place.bucket, key: Data(try upload.required("Key").utf8))
        return (ObjectUploads(client: client, place: object), try upload.required("UploadId"))
    }
}

/// Returns when the store takes an object again, after a restart or a pause. SeaweedFS lists its buckets seconds before.
func waitForStore() async throws {
    try await withDeadline(.seconds(60)) {
        while true {
            do {
                let files = try await connect(.s3Main, limits: faultLimits)
                defer { files.disconnect() }
                let probe = path("cfmtest/fault-probe-\(UUID().uuidString)")
                try await files.writeFile(probe, Data("x".utf8))
                return try await files.remove(probe)
            } catch {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

/// One copy of `f` by the real transfer queue, between memory and a folder of an S3 store.
struct FaultedCopy {
    struct Result {
        let state: JobState
        /// Of each run of the item that failed.
        let errors: [VFSError]
        /// When each run started, and when each of those that failed ended.
        let starts: [ContinuousClock.Instant]
        let failures: [ContinuousClock.Instant]
        /// How often a run got past another `block` bytes of the source.
        let blocks: Int
    }

    static let block: UInt64 = 256 << 10

    let memory: InMemoryFileSystem
    let s3: FileSystemID
    let folder: VFSPath
    var connect: @Sendable (FileSystemID) async throws -> S3FileSystem = {
        try await S3BackendTests.connect(.s3Main, id: $0, limits: faultLimits, sizes: smallParts)
    }
    /// When the first run starts, with its session already there.
    var onStart: @Sendable () async throws -> Void = {}
    /// When the first run has read this much of its source.
    var atBytes: (UInt64, @Sendable () async throws -> Void)?
    /// After a run that failed, before the next one.
    var afterFailure: @Sendable () async throws -> Void

    /// Copies `f` from the folder to the root of the memory, or the other way.
    func run(fromMemory: Bool, size: UInt64) async throws -> Result {
        let ends = Recorder<Job>()
        let blocks = Recorder<UInt64>()
        let performer = Performer(onStart: onStart, afterFailure: afterFailure)
        var faults = stride(from: Self.block, through: size, by: Int(Self.block)).map { bytes in
            FaultyFileSystem.Fault.hook(.read, atBytes: bytes) { blocks.append(bytes) }
        }
        if let (bytes, action) = atBytes {
            faults.append(
                .hook(.read, atBytes: bytes) {
                    guard performer.starts.values.count == 1 else { return }
                    do { try await action() } catch { Issue.record(error) }
                })
        }
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast,
            sessions: Sessions(memory: memory, s3: s3, connect: connect, faults: faults), settings: EngineSettings(),
            clock: .system, performer: performer,
            retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) })
        ) { if $0.state.isTerminal || $0.state == .paused { ends.append($0) } }
        let stored = Location(fileSystem: s3, path: folder)
        let inMemory = Location(fileSystem: memory.id, path: .root)
        let (source, target) = fromMemory ? (inMemory, stored) : (stored, inMemory)
        let file = Location(fileSystem: source.fileSystem, path: try source.path.appending("f"))
        try await queue.submit(
            JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: target)))
        try await withDeadline(.seconds(90)) {
            while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        return Result(
            state: try #require(ends.values.first).state, errors: performer.errors.values,
            starts: performer.starts.values, failures: performer.failures.values, blocks: blocks.values.count)
    }

    private struct Performer: ItemPerformer {
        let onStart: @Sendable () async throws -> Void
        let afterFailure: @Sendable () async throws -> Void
        let errors = Recorder<VFSError>()
        let starts = Recorder<ContinuousClock.Instant>()
        let failures = Recorder<ContinuousClock.Instant>()
        private let path = DataPath()

        func perform(_ work: ItemWork) async throws -> ItemDetails {
            starts.append(.now)
            if starts.values.count == 1 { try await onStart() }
            do {
                return try await path.perform(work)
            } catch {
                failures.append(.now)
                if let error = error as? VFSError { errors.append(error) }
                try await afterFailure()
                throw error
            }
        }

        func removeMany(
            _ items: [TransferItem], on fileSystem: any FileSystem
        ) async throws -> [JobItemID: VFSError] { try await path.removeMany(items, on: fileSystem) }

        func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
            try await path.discard(item, on: destination)
        }

        func takeBack(
            _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
        ) async throws -> ParkedFile { try await path.takeBack(item, cycle, on: fileSystem) }
    }

    private struct Sessions: SessionProvider {
        let memory: InMemoryFileSystem
        let s3: FileSystemID
        let connect: @Sendable (FileSystemID) async throws -> S3FileSystem
        let faults: [FaultyFileSystem.Fault]

        func status(of fileSystem: FileSystemID) -> SessionStatus {
            SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
            fileSystem == memory.id ? memory : try await connect(s3)
        }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            if fileSystem == memory.id {
                return TransferSession(fileSystem: FaultyFileSystem(memory, faults: faults)) {}
            }
            let session = try await connect(s3)
            return TransferSession(fileSystem: FaultyFileSystem(session, faults: faults)) { session.disconnect() }
        }
    }
}
