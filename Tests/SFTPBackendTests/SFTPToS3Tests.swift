import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import S3Backend
@testable import SFTPBackend

/// The transfer queue between an SSH server and a bucket. It is in this target, because the SSH login helper is here.
///
/// That `removeMany` sends DeleteObjects is shown on the wire by `manyAreRemovedAThousandAtATime` of
/// `Tests/S3BackendTests/OperationsTests.swift`, with the exchange `POST /b?delete=`.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Integration_Transfer_SFTPToS3 {
    @Test(.requires(.sshMain), .requires(.s3Main)) func aTreeThereAndBack() async throws {
        try await withBothSides { sftp, s3, transfers, calls in
            let back = try sftp.from.appending("back")
            try await sftp.files.createDirectory(back)
            let tree = try sftp.from.appending("tree é")
            try await makeTree(tree, on: sftp.files)
            let copied = try s3.folder.appending("tree é")

            try await transfers.run(copy(tree, on: sftp.files.id, to: s3.folder, on: s3.files.id))
            try await transfers.run(copy(copied, on: s3.files.id, to: back, on: sftp.files.id))

            let original = try await contents(of: tree, on: sftp.files)
            #expect(original.count == 9)
            #expect(try await contents(of: copied, on: s3.files) == original)
            #expect(try await contents(of: back.appending("tree é"), on: sftp.files) == original)
        }
    }

    @Test(.requires(.sshMain), .requires(.s3Main)) func uploadWithoutATemporaryNameThenDelete() async throws {
        try await withBothSides { sftp, s3, transfers, calls in
            let tree = try sftp.from.appending("tree é")
            try await makeTree(tree, on: sftp.files)
            let copied = try s3.folder.appending("tree é")
            let files = try await entries(below: tree, on: sftp.files).filter { $0.value.entry.kind == .file }.keys.map
            {
                try copied.appending(contentsOf: $0)
            }
            #expect(files.count == 6)

            try await transfers.run(copy(tree, on: sftp.files.id, to: s3.folder, on: s3.files.id))

            let writes = calls.values.compactMap { if case .openWrite(let path) = $0 { path } else { nil } }
            #expect(writes.count == 6)
            #expect(Set(writes) == Set(files))
            #expect(!calls.values.contains { if case .rename = $0 { true } else { false } })

            let before = calls.values.count
            try await transfers.run(
                JobSpec(operation: .delete(targets: [Location(fileSystem: s3.files.id, path: copied)])))

            let deletion = calls.values.dropFirst(before)
            let bulk = deletion.compactMap { if case .removeMany(let paths) = $0 { paths } else { nil } }
            #expect(!bulk.isEmpty)
            #expect(bulk.joined().count == 6)
            #expect(Set(bulk.joined()) == Set(files))
            let single = deletion.compactMap {
                if case .remove(let path, let isDirectory) = $0 { (path: path, isDirectory: isDirectory) } else { nil }
            }
            #expect(single.allSatisfy { $0.isDirectory == true && !files.contains($0.path) })

            let fresh = try await connectToS3(s3.files.id)
            defer { fresh.disconnect() }
            #expect(try await fresh.entries(s3.folder).map(\.name.display) == [])
        }
    }

    private func copy(
        _ source: VFSPath, on: FileSystemID, to directory: VFSPath, on other: FileSystemID
    ) -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: Location(fileSystem: on, path: source))],
                destinationDirectory: Location(fileSystem: other, path: directory)))
    }

    /// A scratch folder on the server, one in the bucket and a queue between them. Every session of the bucket that the
    /// queue gets records its calls.
    private func withBothSides(
        _ body: (
            (files: SFTPFileSystem, from: VFSPath), (files: S3FileSystem, folder: VFSPath), Transfers, Recorder<Call>
        ) async throws -> Void
    ) async throws {
        let s3 = try await connectToS3(.connection(UUID()))
        defer { s3.disconnect() }
        let sftp = try await SFTPSide.open()
        try await withCleanup {
            try await withFolders(sftp, s3, body)
        } cleanup: {
            try await sftp.close()
        }
    }

    private func withFolders(
        _ sftp: SFTPSide, _ s3: S3FileSystem,
        _ body: (
            (files: SFTPFileSystem, from: VFSPath), (files: S3FileSystem, folder: VFSPath), Transfers, Recorder<Call>
        ) async throws -> Void
    ) async throws {
        let name = "transfer-\(UUID().uuidString)"
        let id = s3.id
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let from = try sftp.scratch(name)
        let folder = try VFSPath.root.appending("cfmtest").appending(name)
        try await withCleanup {
            try await sftp.files.createDirectory(from)
            try await s3.createDirectory(folder)

            let calls = Recorder<Call>()
            // As the pool does it.
            let status = SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true,
                canRemoveMany: s3.capabilities(at: .root).bulkRemove)
            let bucket = TransferSide(files: RecordingFileSystem(base: s3, calls: calls), status: status) {
                let session = try await connectToS3(id)
                return TransferSession(fileSystem: RecordingFileSystem(base: session, calls: calls)) {
                    session.disconnect()
                }
            }
            let transfers = try await Transfers.open(journal: journal, sides: [sftp.side, bucket])
            try await body((sftp.files, from), (s3, folder), transfers, calls)
        } cleanup: {
            try? FileManager.default.removeItem(at: journal)
            try? await sftp.files.removeTree(from)
            try await removeKeys(s3.client, in: folder)
        }
    }
}

extension VFSPath {
    /// `names` with "/" between them.
    fileprivate func appending(contentsOf names: String) throws -> VFSPath {
        try names.split(separator: "/").reduce(self) { try $0.appending(String($1)) }
    }
}

private func connectToS3(_ id: FileSystemID) async throws -> S3FileSystem {
    let address = try #require(TestEndpoints.current.value(for: TestServer.s3Main.key))
    let port = try #require(address.split(separator: ":").last)
    var configuration = S3Configuration(
        endpoint: try #require(URL(string: "http://127.0.0.1:\(port)")),
        accessKeyID: try #require(TestEndpoints.s3AccessKey))
    configuration.usesPathStyle = true
    let key = try #require(TestEndpoints.s3SecretKey)
    return try await S3FileSystem.connect(configuration, id: id) { _ in Secret(bytes: Array(key.utf8)) }
}

/// By key, as `removeObjects` of the S3 tests: SeaweedFS goes on listing a folder without objects, so that a walk
/// through the folders fails.
private func removeKeys(_ client: S3Client, in folder: VFSPath) async throws {
    let place = try #require(Place(folder))
    var keys: [Data] = []
    var token: String?
    repeat {
        var request = S3Request(method: "GET", bucket: place.bucket)
        request.query = [
            ("list-type", Data("2".utf8)), ("encoding-type", Data("url".utf8)), ("prefix", place.prefix),
        ]
        if let token { request.query.append(("continuation-token", Data(token.utf8))) }
        let page = try ObjectListing(await client.document(request))
        keys += page.objects.map(\.key)
        token = page.nextToken
    } while token != nil
    for key in keys { try await client.head(Place(bucket: place.bucket, key: key).request("DELETE")) }
}

private enum Call: Sendable {
    case openWrite(VFSPath)
    case rename
    /// `isDirectory` is nil for the `remove` that does not say.
    case remove(VFSPath, isDirectory: Bool?)
    case removeMany([VFSPath])
}

/// Passes every call on to `base`, the sinks included, and records those that change the bucket.
private struct RecordingFileSystem: FileSystem {
    let base: S3FileSystem
    let calls: Recorder<Call>

    var id: FileSystemID { base.id }

    func capabilities(at path: VFSPath) async throws -> Capabilities { base.capabilities(at: path) }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { base.list(directory) }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await base.stat(path, followSymlinks: followSymlinks)
    }
    func makeName(_ display: String) async throws -> FileName { try base.makeName(display) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await base.openRead(path, offset: offset)
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        calls.append(.openWrite(path))
        return try await base.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws { try await base.createDirectory(path) }
    func remove(_ path: VFSPath) async throws {
        calls.append(.remove(path, isDirectory: nil))
        try await base.remove(path)
    }
    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        calls.append(.remove(path, isDirectory: isDirectory))
        try await base.remove(path, isDirectory: isDirectory)
    }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        calls.append(.rename)
        try await base.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try base.setAttributes(path, changes)
    }
    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await base.copyWithinFileSystem(from, to: to, progress: progress)
    }
    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await base.checksum(path, algorithm: algorithm)
    }
    func freeSpace(at path: VFSPath) async throws -> UInt64 { try await base.freeSpace(at: path) }
    func trash(_ path: VFSPath) async throws -> VFSPath? { try await base.trash(path) }
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        calls.append(.removeMany(paths))
        return try await base.removeMany(paths)
    }
    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await base.resumableWriteOffset(path, uploadID: uploadID)
    }
    func createSymlink(at path: VFSPath, target: String) async throws {
        try await base.createSymlink(at: path, target: target)
    }
}
