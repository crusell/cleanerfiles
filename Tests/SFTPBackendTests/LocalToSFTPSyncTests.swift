import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend
@testable import TransferEngine

/// A sync of a folder on this machine with one on `sshd-main`.
///
/// `SyncedFolders` never uses the Trash: `LocalFS` would put what is deleted into the real Trash of the user.
@Suite(.serialized, .tags(.ssh, .localDisk), .timeLimit(.minutes(5)))
struct Integration_Sync_LocalToSFTP {
    /// The seed makes the trees.
    @Test(
        .requires(.sshMain),
        arguments: [(SyncSpec.Mode.oneWay, UInt64(1)), (.mirror, 2), (.twoWay, 3)])
    func aSeededTreeEndsWithAnEmptyPlan(mode: SyncSpec.Mode, seed: UInt64) async throws {
        try await withFolders { folders in
            let trees = SeededTrees(seed: seed, mode: mode, sourceLink: true, destinationLink: true)
            try await folders.expectSynced(trees, mode)
        }
    }

    @Test(.requires(.sshMain)) func whatHasChangedSinceTheComparisonIsLeftAsItIs() async throws {
        try await withFolders { folders in
            let trees = SeededTrees(seed: 4, mode: .mirror, sourceLink: true, destinationLink: true)
            try await folders.expectChangedEntriesToBeSkipped(trees)
        }
    }

    /// An empty folder on each side, both of the test's own, which are removed afterwards.
    private func withFolders(_ body: (SyncedFolders) async throws -> Void) async throws {
        let name = "sync-\(UUID().uuidString)"
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let local = temporary.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try await withCleanup {
            let sftp = try await SFTPSide.open()
            try await withCleanup {
                let remote = try sftp.scratch(name)
                try await sftp.files.createDirectory(remote)
                try await withCleanup {
                    try await body(
                        SyncedFolders(
                            source: .init(side: Self.localSide, root: try DiskFileSystem.path(local.path)),
                            destination: .init(side: sftp.side, root: remote), direction: .leftToRight,
                            journal: temporary.appendingPathComponent("journal")))
                } cleanup: {
                    try await sftp.files.removeTree(remote)
                }
            } cleanup: {
                try await sftp.close()
            }
        } cleanup: {
            try FileManager.default.removeItem(at: temporary)
        }
    }

    /// As the pools of the engine have it.
    private static var localSide: TransferSide {
        TransferSide(
            files: LocalFS(),
            status: SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) {
            TransferSession(fileSystem: LocalFS()) {}
        }
    }
}
