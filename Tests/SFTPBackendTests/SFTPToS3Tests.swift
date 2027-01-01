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
        try await withBothSides { sftp, s3, transfers, s3Calls in
            let back = try sftp.from.appending("back")
            try await sftp.files.createDirectory(back)
            let tree = try sftp.from.appending("tree é")
            try await sftp.files.makeTransferTree(tree)
            let copied = try s3.folder.appending("tree é")

            try await transfers.run(copy(tree, on: sftp.files.id, to: s3.folder, on: s3.files.id))
            try await transfers.run(copy(copied, on: s3.files.id, to: back, on: sftp.files.id))

            let original = try await sftp.files.contents(below: tree)
            #expect(original.count == 9)
            #expect(try await s3.files.contents(below: copied) == original)
            #expect(try await sftp.files.contents(below: back.appending("tree é")) == original)
        }
    }

    @Test(.requires(.sshMain), .requires(.s3Main)) func uploadWithoutATemporaryNameThenDelete() async throws {
        try await withBothSides { sftp, s3, transfers, s3Calls in
            let tree = try sftp.from.appending("tree é")
            try await sftp.files.makeTransferTree(tree)
            let copied = try s3.folder.appending("tree é")
            let files = try await sftp.files.entries(below: tree).filter { $0.value.entry.kind == .file }.keys.map {
                try copied.appending(contentsOf: $0)
            }
            #expect(files.count == 6)

            try await transfers.run(copy(tree, on: sftp.files.id, to: s3.folder, on: s3.files.id))

            let writes = s3Calls.calls(.openWrite).flatMap(\.paths)
            #expect(writes.count == 6)
            #expect(Set(writes) == Set(files))
            #expect(s3Calls.calls(.rename) == [])

            let before = s3Calls.calls.count
            try await transfers.run(
                JobSpec(operation: .delete(targets: [Location(fileSystem: s3.files.id, path: copied)])))

            let deletion = s3Calls.calls.dropFirst(before)
            let bulk = deletion.filter { $0.operation == .removeMany }.map(\.paths)
            #expect(!bulk.isEmpty)
            #expect(bulk.joined().count == 6)
            #expect(Set(bulk.joined()) == Set(files))
            let single = deletion.filter { $0.operation == .remove }
            #expect(single.allSatisfy { $0.isDirectory == true && !files.contains($0.paths[0]) })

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
            (files: SFTPFileSystem, from: VFSPath), (files: S3FileSystem, folder: VFSPath), Transfers,
            RecordingFileSystem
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
            (files: SFTPFileSystem, from: VFSPath), (files: S3FileSystem, folder: VFSPath), Transfers,
            RecordingFileSystem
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

            let recorded = RecordingFileSystem(s3)
            // As the pool does it.
            let status = SessionStatus(
                isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true,
                canRemoveMany: s3.capabilities(at: .root).bulkRemove)
            let bucket = TransferSide(files: recorded, status: status) {
                let session = try await connectToS3(id)
                return TransferSession(fileSystem: RecordingFileSystem(session, sharingCallsOf: recorded)) {
                    session.disconnect()
                }
            }
            let transfers = try await Transfers.open(journal: journal, sides: [sftp.side, bucket])
            try await body((sftp.files, from), (s3, folder), transfers, recorded)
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
