import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import FTPBackend
@testable import TransferEngine

/// A sync of a folder on this machine with one on an FTP server. Before each item the sync asks for it again with
/// `stat`, and what that says has to agree with the listing.
///
/// Links are left out, because FTP makes none.
@Suite(.serialized, .tags(.localDisk), .timeLimit(.minutes(5)))
struct Integration_Sync_FTP {
    /// SFTPGo lists with `MLSD` and lets the client set the date of a file.
    @Test(
        .requires(.ftpSFTPGo),
        arguments: [
            (SyncSpec.Mode.oneWay, SyncSpec.Direction.leftToRight, UInt64(11)), (.oneWay, .rightToLeft, 12),
            (.mirror, .leftToRight, 13), (.twoWay, .leftToRight, 14),
        ])
    func aSeededTreeEndsWithAnEmptyPlan(
        mode: SyncSpec.Mode, direction: SyncSpec.Direction, seed: UInt64
    ) async throws {
        try await withFolders(on: .ftpSFTPGo, direction) { folders in
            try await folders.expectSynced(
                SeededTrees(seed: seed, mode: mode, sourceLink: false, destinationLink: false), mode)
        }
    }

    /// vsftpd has only `LIST`, which gives the time to the minute and without a zone, where `stat` has that of `MDTM`.
    /// It sets no dates, so every file there is a new one.
    @Test(.requires(.ftpMain), arguments: [SyncSpec.Direction.leftToRight, .rightToLeft])
    func aServerWithOnlyLISTIsMirrored(direction: SyncSpec.Direction) async throws {
        try await withFolders(on: .ftpMain, direction) { try await $0.expectNewFilesMirrored() }
    }

    /// An empty folder on each side, both of the test's own, which are removed afterwards. The one on the server is on
    /// the right, and `.rightToLeft` makes it the source.
    private func withFolders(
        on server: TestServer, _ direction: SyncSpec.Direction, _ body: (SyncedFolders) async throws -> Void
    ) async throws {
        let name = "sync-\(UUID().uuidString)"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let folder = temporary.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await withCleanup {
            let ftp = try await connectToFTP(server)
            try await withCleanup {
                let remote = try ftp.scratch(name)
                try await ftp.createDirectory(remote)
                try await withCleanup {
                    let left = SyncedFolders.Folder(side: localSide, root: try DiskFileSystem.path(folder.path))
                    let right = SyncedFolders.Folder(side: ftp.side(on: server), root: remote)
                    let isToServer = direction == .leftToRight
                    try await body(
                        SyncedFolders(
                            source: isToServer ? left : right, destination: isToServer ? right : left,
                            direction: direction, journal: temporary.appendingPathComponent("journal")))
                } cleanup: {
                    try await ftp.removeTree(remote)
                }
            } cleanup: {
                await ftp.disconnect()
            }
        } cleanup: {
            try FileManager.default.removeItem(at: temporary)
        }
    }
}
