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
            try await make(tree, on: servers.ftp)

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

            let original = try await contents(of: tree, on: servers.ftp)
            #expect(original.count == 9)
            #expect(try await contents(of: copied, on: servers.dav) == original)
            #expect(try await contents(of: back.appending("tree é"), on: servers.ftp) == original)
        } cleanup: {
            try? FileManager.default.removeItem(at: journal)
            try? await servers.ftp.removeTree(ftp)
            try? await servers.dav.removeTree(dav)
            await servers.ftp.disconnect()
            servers.dav.disconnect()
        }
    }

    private func make(_ tree: VFSPath, on files: any FileSystem) async throws {
        let inner = try tree.appending("inner +%20&")
        for folder in [tree, inner, try inner.appending("deep"), try tree.appending("empty")] {
            try await files.createDirectory(folder)
        }
        let large = SeededContent(seed: 5).bytes(at: 0, count: (5 << 20) + 1)
        for (file, content) in [
            (try tree.appending("large"), large), (try tree.appending(".hidden"), Data("a".utf8)),
            (try inner.appending("nothing"), Data()), (try inner.appending("\u{1F600} #?'"), Data("b\r\n".utf8)),
            (try inner.appending("deep").appending("c"), Data("c".utf8)),
            (try tree.appending(" space"), Data("d".utf8)),
        ] {
            try await files.writeFile(file, content)
        }
    }

    /// The content of each file and nil for each folder, by the path below `folder`.
    private func contents(of folder: VFSPath, on files: any FileSystem) async throws -> [String: Data?] {
        var result: [String: Data?] = [:]
        for entry in try await files.entries(folder) {
            let path = try folder.appending(entry.name)
            if entry.kind == .directory {
                result.updateValue(nil, forKey: entry.name.display)
                for (name, content) in try await contents(of: path, on: files) {
                    result.updateValue(content, forKey: "\(entry.name.display)/\(name)")
                }
            } else {
                result.updateValue(try await files.readAll(path), forKey: entry.name.display)
            }
        }
        return result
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
