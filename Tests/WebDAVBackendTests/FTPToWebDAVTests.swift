import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend
@testable import WebDAVBackend

/// The transfer queue between two real servers, with a session of its own for each transfer.
@Suite(.serialized, .tags(.ftp), .timeLimit(.minutes(2)))
struct Integration_Transfer_FTPToWebDAV {
    @Test(.requires(.ftpMain), .requires(.davApache)) func aTreeThereAndBack() async throws {
        let servers = try await Servers()
        let name = "transfer-\(UUID().uuidString)"
        let ftp = try path(String(decoding: #require(servers.ftp.session.home), as: UTF8.self)).appending("scratch")
            .appending(name)
        let dav = try VFSPath.root.appending(name)
        let journal = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try await withCleanup {
            try await servers.ftp.createDirectory(ftp)
            try await servers.dav.createDirectory(dav)
            let back = try ftp.appending("back")
            try await servers.ftp.createDirectory(back)
            let tree = try ftp.appending("tree é")
            try await servers.ftp.makeTransferTree(tree)

            let ends = Recorder<Job>()
            let queue = try await TransferQueue.open(
                directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: servers,
                settings: EngineSettings(), clock: .system, performer: DataPath()
            ) { if $0.state.isTerminal { ends.append($0) } }
            func copy(_ source: Location, to directory: Location) async throws {
                let count = ends.values.count
                try await queue.submit(
                    JobSpec(operation: .copy(sources: [SourceRef(location: source)], destinationDirectory: directory)))
                try await withDeadline(.seconds(60)) {
                    while ends.values.count == count { try await Task.sleep(for: .milliseconds(10)) }
                }
                try #require(ends.values.last?.state == .completed)
            }
            let copied = try dav.appending("tree é")
            try await copy(
                Location(fileSystem: servers.ftp.id, path: tree), to: Location(fileSystem: servers.dav.id, path: dav))
            try await copy(
                Location(fileSystem: servers.dav.id, path: copied), to: Location(fileSystem: servers.ftp.id, path: back)
            )

            let original = try await servers.ftp.contents(below: tree)
            #expect(original.count == 9)
            #expect(try await servers.dav.contents(below: copied) == original)
            #expect(try await servers.ftp.contents(below: back.appending("tree é")) == original)
        } cleanup: {
            try? FileManager.default.removeItem(at: journal)
            try? await servers.ftp.removeTree(ftp)
            try? await servers.dav.removeTree(dav)
            await servers.ftp.disconnect()
            servers.dav.disconnect()
        }
    }
}

private struct Servers: SessionProvider {
    let ftp: FTPFileSystem
    let dav: WebDAVFileSystem

    init() async throws {
        ftp = try await Self.connectToFTP(.connection(UUID()))
        dav = try await connect(.davApache, id: .connection(UUID()))
    }

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        SessionStatus(
            isConnected: true, transferSlots: 2, canResumeRead: true, canResumeWrite: fileSystem == ftp.id,
            canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        if fileSystem == ftp.id { ftp } else { dav }
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        if fileSystem == ftp.id {
            let session = try await Self.connectToFTP(ftp.id)
            return TransferSession(fileSystem: session) { await session.disconnect() }
        }
        let session = try await connect(.davApache, id: dav.id)
        return TransferSession(fileSystem: session) { session.disconnect() }
    }

    private static func connectToFTP(_ id: FileSystemID) async throws -> FTPFileSystem {
        let address = try #require(TestEndpoints.ftpMain).split(separator: ":")
        let port = try #require(UInt16(address[1]))
        let user = try #require(TestEndpoints.user)
        var spec = ConnectionSpec(protocol: .ftp, host: String(address[0]))
        spec.port = port
        spec.user = user
        let password = try #require(TestEndpoints.password)
        let session = try await FTPSession.connect(
            to: spec, makeTLSConfiguration: { throw VFSError.unsupported(operation: "TLS") },
            needCredential: { _ in Secret(bytes: password.utf8) })
        return FTPFileSystem(id: id, session: session)
    }
}
