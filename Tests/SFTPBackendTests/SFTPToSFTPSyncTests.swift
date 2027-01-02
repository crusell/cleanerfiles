import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// A sync between two SFTP servers: `sshd-main` on the left and SFTPGo on the right.
///
/// SFTPGo makes no links, so it is the source and `sshd-main`, with the only link, is the destination. Two-way would copy
/// that link to SFTPGo, and therefore has none.
///
/// Neither side is local, and no Trash is used anyway: see `SyncedFolders`.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(5)))
struct Integration_Sync_SFTPToSFTP {
    /// The seed makes the trees.
    @Test(
        .requires(.sshMain), .requires(.sshSFTPGo),
        arguments: [(SyncSpec.Mode.oneWay, UInt64(5)), (.mirror, 6), (.twoWay, 7)])
    func aSeededTreeEndsWithAnEmptyPlan(mode: SyncSpec.Mode, seed: UInt64) async throws {
        try await withFolders { folders in
            let trees = SeededTrees(seed: seed, mode: mode, sourceLink: false, destinationLink: mode != .twoWay)
            try await folders.expectSynced(trees, mode)
        }
    }

    @Test(.requires(.sshMain), .requires(.sshSFTPGo))
    func whatHasChangedSinceTheComparisonIsLeftAsItIs() async throws {
        try await withFolders { folders in
            let trees = SeededTrees(seed: 8, mode: .mirror, sourceLink: false, destinationLink: true)
            try await folders.expectChangedEntriesToBeSkipped(trees)
        }
    }

    /// An empty folder on each server, both of the test's own, which are removed afterwards.
    private func withFolders(_ body: (SyncedFolders) async throws -> Void) async throws {
        let name = "sync-\(UUID().uuidString)"
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try await withCleanup {
            try await withFolder(on: .sshMain, name) { destination in
                try await withFolder(on: .sshSFTPGo, name) { source in
                    try await body(
                        SyncedFolders(
                            source: source, destination: destination, direction: .rightToLeft, journal: journal))
                }
            }
        } cleanup: {
            // Not there if the test has failed before the queue was opened.
            if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
        }
    }

    private func withFolder(
        on server: TestServer, _ name: String, _ body: (SyncedFolders.Folder) async throws -> Void
    ) async throws {
        let sftp = try await SFTPSide.open(to: server)
        try await withCleanup {
            let folder = try sftp.scratch(name)
            try await sftp.files.createDirectory(folder)
            try await withCleanup {
                try await body(SyncedFolders.Folder(side: sftp.side, root: folder))
            } cleanup: {
                try await sftp.files.removeTree(folder)
            }
        } cleanup: {
            try await sftp.close()
        }
    }
}
