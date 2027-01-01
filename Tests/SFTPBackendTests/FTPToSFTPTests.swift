import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend
@testable import SFTPBackend

/// The transfer queue between two real servers, with a session of its own for each transfer.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Integration_Transfer_FTPToSFTP {
    @Test(.requires(.ftpMain), .requires(.sshMain)) func aTreeThereAndBack() async throws {
        let ftp = try await Self.connectToFTP(.connection(UUID()))
        try await withCleanup {
            let sftp = try await SFTPSide.open()
            try await withCleanup {
                try await copyThereAndBack(ftp, sftp)
            } cleanup: {
                try await sftp.close()
            }
        } cleanup: {
            await ftp.disconnect()
        }
    }

    private func copyThereAndBack(_ ftp: FTPFileSystem, _ sftp: SFTPSide) async throws {
        let ftpID = ftp.id
        let name = "transfer-\(UUID().uuidString)"
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let home = try #require(ftp.session.home)
        let from = try VFSPath(components: home.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
            .appending("scratch").appending(name)
        let to = try sftp.scratch(name)
        try await withCleanup {
            try await ftp.createDirectory(from)
            try await sftp.files.createDirectory(to)
            let back = try from.appending("back")
            try await ftp.createDirectory(back)
            let tree = try from.appending("tree é")
            try await makeTree(tree, on: ftp)
            // Not what either server gives a new file.
            try await ftp.setAttributes(tree.appending("large"), AttributeChanges(permissions: 0o600))

            let ftpSide = TransferSide(
                files: ftp,
                status: SessionStatus(
                    isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: true,
                    canRemoveMany: false)
            ) {
                let session = try await Self.connectToFTP(ftpID)
                return TransferSession(fileSystem: session) { await session.disconnect() }
            }
            let transfers = try await Transfers.open(journal: journal, sides: [ftpSide, sftp.side])
            func copy(_ source: VFSPath, on: FileSystemID, to directory: VFSPath, on other: FileSystemID) async throws {
                try await transfers.run(
                    JobSpec(
                        operation: .copy(
                            sources: [SourceRef(location: Location(fileSystem: on, path: source))],
                            destinationDirectory: Location(fileSystem: other, path: directory)),
                        preservePermissions: true))
            }
            let copied = try to.appending("tree é")
            let returned = try back.appending("tree é")
            try await copy(tree, on: ftpID, to: to, on: sftp.files.id)
            try await copy(copied, on: sftp.files.id, to: back, on: ftpID)

            let original = try await contents(of: tree, on: ftp)
            #expect(original.count == 9)
            #expect(try await contents(of: copied, on: sftp.files) == original)
            #expect(try await contents(of: returned, on: ftp) == original)
            try await expectAttributes(of: copied, on: sftp.files, asOf: tree, on: ftp)
            try await expectAttributes(of: returned, on: ftp, asOf: tree, on: ftp)
        } cleanup: {
            try? FileManager.default.removeItem(at: journal)
            try? await ftp.removeTree(from)
            try? await sftp.files.removeTree(to)
        }
    }

    /// Permissions, and modification times where the destination can keep them: `vsftpd` cannot.
    private func expectAttributes(
        of copy: VFSPath, on destination: any FileSystem, asOf original: VFSPath, on source: any FileSystem
    ) async throws {
        let there = try await destination.capabilities(at: copy)
        #expect(there.posixPermissions)
        #expect(try await source.capabilities(at: original).posixPermissions)
        let copies = try await entries(below: copy, on: destination)
        for (name, found) in try await entries(below: original, on: source) {
            let entry = found.entry
            let other = try #require(copies[name]?.entry, "\(name)")
            #expect(other.kind == entry.kind, "\(name)")
            // A folder takes a date only afterwards.
            if there.setModified || entry.kind == .file && there.setModifiedOnWrite {
                let (first, second) = (try #require(entry.modified), try #require(other.modified))
                let step = max(first.precision.seconds, second.precision.seconds)
                #expect(abs(first.seconds - second.seconds) < step + 1, "\(name)")
            }
            let mode = try #require(entry.permissions?.mode, "\(name)")
            #expect(other.permissions.map { $0.mode & 0o777 } == mode & 0o777, "\(name)")
        }
    }

    private static func connectToFTP(_ id: FileSystemID) async throws -> FTPFileSystem {
        let address = try #require(TestEndpoints.ftpMain).split(separator: ":")
        let port = try #require(UInt16(address[1]))
        var spec = ConnectionSpec(protocol: .ftp, host: String(address[0]))
        spec.port = port
        let user = try #require(TestEndpoints.user)
        spec.user = user
        let password = try #require(TestEndpoints.password)
        let session = try await FTPSession.connect(
            to: spec, makeTLSConfiguration: { throw VFSError.unsupported(operation: "TLS") },
            needCredential: { _ in Secret(bytes: password.utf8) })
        return FTPFileSystem(id: id, session: session)
    }
}
