import Diagnostics
import EngineProtocol
import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import S3Backend
@testable import TransferEngine
@testable import WebDAVBackend

/// One-way syncs between a folder on this machine and one on the S3 or WebDAV server of the compose stack, in both
/// directions (roadmap task M6-T14): after the run a second comparison finds nothing to do, so the listing and `stat`
/// agree on the size and the time of what was copied, although neither server keeps the time of the source.
@Suite(.serialized, .tags(.localDisk), .timeLimit(.minutes(5)))
struct Integration_Sync_S3 {
    @Test(.requires(.s3Main), arguments: [true, false])
    func oneWay(toTheServer: Bool) async throws {
        let s3 = try await connectToS3(.connection(UUID()))
        let folder = try VFSPath.root.appending("cfmtest").appending("sync-\(UUID().uuidString)")
        try await withCleanup {
            try await s3.createDirectory(folder)
            let side = TransferSide(files: s3, status: try await .http(s3)) {
                let session = try await connectToS3(s3.id)
                return TransferSession(fileSystem: session) { session.disconnect() }
            }
            try await expectOneWaySync(with: .init(side: side, root: folder), toTheServer: toTheServer)
        } cleanup: {
            try await removeKeys(s3.client, in: folder)
            s3.disconnect()
        }
    }
}

@Suite(.serialized, .tags(.localDisk), .timeLimit(.minutes(5)))
struct Integration_Sync_WebDAV {
    @Test(.requires(.davApache), arguments: [true, false])
    func oneWay(toTheServer: Bool) async throws {
        let id = FileSystemID.connection(UUID())
        let dav = try await Self.connect(id)
        let folder = try VFSPath.root.appending("sync-\(UUID().uuidString)")
        try await withCleanup {
            try await dav.createDirectory(folder)
            let side = TransferSide(files: dav, status: try await .http(dav)) {
                let session = try await Self.connect(id)
                return TransferSession(fileSystem: session) { session.disconnect() }
            }
            try await expectOneWaySync(with: .init(side: side, root: folder), toTheServer: toTheServer)
        } cleanup: {
            try await dav.removeTree(folder)
            dav.disconnect()
        }
    }

    private static func connect(_ id: FileSystemID) async throws -> WebDAVFileSystem {
        let address = try #require(TestEndpoints.current.value(for: TestServer.davApache.key))
        let configuration = WebDAVConfiguration(
            url: try #require(URL(string: "http://\(address)/")), user: try #require(TestEndpoints.user))
        let password = try #require(TestEndpoints.password)
        return try await WebDAVFileSystem.connect(configuration, id: id) { _ in Secret(bytes: Array(password.utf8)) }
    }
}

/// A tree without links and times into an empty folder, from this machine or to it.
private func expectOneWaySync(with server: SyncedFolders.Folder, toTheServer: Bool) async throws {
    let name = "sync-\(UUID().uuidString)"
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    let local = temporary.appendingPathComponent("local")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    try await withCleanup {
        let here = SyncedFolders.Folder(side: .local, root: try DiskFileSystem.path(local.path))
        let (source, destination) = toTheServer ? (here, server) : (server, here)
        let folders = SyncedFolders(
            source: source, destination: destination, direction: .leftToRight,
            journal: temporary.appendingPathComponent("journal"))
        try await folders.expectSynced(SeededTrees(source: tree, destination: []), .oneWay)
    } cleanup: {
        try FileManager.default.removeItem(at: temporary)
    }
}

private let tree: [TreeNode] = {
    var seed: UInt64 = 0
    func file(_ name: String, size: UInt64) -> TreeNode {
        seed += 1
        return TreeNode(name, .file(size: size, seed: seed))
    }
    func folder(_ name: String, _ children: [TreeNode]) -> TreeNode { TreeNode(name, .directory(children)) }
    return [
        file("same.txt", size: 100),
        folder("shared", [file("same", size: 10), folder("deeper", [file("same", size: 4096)]), folder("empty", [])]),
        folder("common", TreeBuilder.random(seed: 7)),
        folder(
            "only-source",
            [file("nothing", size: 0), file("large", size: (3 << 20) + 1), file("smörgås-é.txt", size: 9)]),
    ]
}()

extension SessionStatus {
    /// As the pool has it for a connection.
    fileprivate static func http(_ files: any FileSystem) async throws -> SessionStatus {
        SessionStatus(
            isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true,
            canRemoveMany: try await files.capabilities(at: .root).bulkRemove)
    }
}
