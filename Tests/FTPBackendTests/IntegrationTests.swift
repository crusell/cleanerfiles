import Diagnostics
import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// Each operation on each server, over plain FTP and in a folder of its own.
@Suite(.serialized, .tags(.ftp), .timeLimit(.minutes(2)))
struct Integration_FTP_Basics {
    @Test(.requires(.ftpMain)) func vsftpd() async throws { try await operations(.ftpMain) }
    @Test(.requires(.ftpLegacy)) func vsftpdLegacy() async throws { try await operations(.ftpLegacy) }
    @Test(.requires(.ftpSFTPGo)) func sftpgo() async throws { try await operations(.ftpSFTPGo) }
    @Test(.requires(.ftpProFTPD)) func proftpd() async throws { try await operations(.ftpProFTPD) }

    /// The names that `seed/legacy.sh` makes, and new ones with the same bytes.
    @Test(.requires(.ftpLegacy)) func namesInOldEncodings() async throws {
        try await inFolder(of: fileSystem(.ftpLegacy)) { files, home, folder in
            let legacy = try home.appending("legacy")
            let entries = try await files.entries(legacy)
            let cafe = FileName(raw: Data("latin1-caf".utf8 + [0xE9] + ".txt".utf8))
            let table = FileName(raw: Data("sjis-".utf8 + [0x95, 0x5C] + ".txt".utf8))
            #expect(Set(entries.map(\.name)).isSuperset(of: [cafe, table]))
            #expect(entries.count == 5)
            // `я` in windows-1251, which is the mark of a command in Telnet.
            for name in entries.map(\.name) + [
                FileName(raw: Data([0x61, 0xFF, 0x62])), FileName(raw: Data([0xFF, 0xFF])),
            ] {
                if entries.contains(where: { $0.name == name }) {
                    #expect(try await files.readAll(legacy.appending(name)) == Data("legacy\n".utf8))
                }
                let copy = try folder.appending(name)
                try await files.writeFile(copy, Data("copy".utf8))
                #expect(try await files.entries(folder).map(\.name.raw) == [name.raw])
                #expect(try await files.stat(copy, followSymlinks: true).size == 4)
                let moved = try folder.appending(FileName(raw: name.raw + Data([0xE9])))
                try await files.rename(copy, to: moved, overwrite: false)
                #expect(try await files.entries(folder).map(\.name.raw) == [name.raw + Data([0xE9])])
                try await files.remove(moved)
            }
        }
    }

    private func operations(_ server: TestServer) async throws {
        try await inFolder(of: fileSystem(server)) { files, home, folder in
            #expect(try await files.entries(folder) == [])
            let size = 3 << 20
            let content = SeededContent(seed: 9).bytes(at: 0, count: size)
            let file = try folder.appending(" a +%é&'\"\u{1F600}")
            try await files.writeFile(file, content, options: WriteOptions(mode: .create, expectedSize: UInt64(size)))
            #expect(try await files.readAll(file) == content)
            await expect(.alreadyExists(file)) { try await files.writeFile(file, Data()) }
            for offset in [1, size - 1, size] {
                let rest = try await readAll(files.openRead(file, offset: UInt64(offset)))
                #expect(rest.elementsEqual(content.dropFirst(offset)), "offset \(offset)")
            }
            let entry = try await files.stat(file, followSymlinks: true)
            #expect(entry.kind == .file)
            #expect(entry.size == UInt64(size))
            #expect(try await files.entries(folder).map(\.name) == file.components.suffix(1))
            await expect(.notADirectory(file)) { _ = try await files.entries(file) }

            // An upload in two parts.
            let half = try folder.appending("half")
            try await files.writeFile(half, content.prefix(size / 2))
            let resume = WriteOptions(mode: .resume(at: UInt64(size / 2)), expectedSize: UInt64(size))
            if server.key == TestServer.ftpProFTPD.key {
                // It has no `AllowStoreRestart`.
                await expect(.unsupported(operation: "resume")) { _ = try await files.openWrite(half, options: resume) }
            } else {
                try await files.writeFile(half, content.dropFirst(size / 2), options: resume)
                #expect(try await files.readAll(half) == content)
                await expect(.unsupported(operation: "resume")) { _ = try await files.openWrite(half, options: resume) }
            }

            // An aborted upload leaves the session usable.
            let sink = try await files.openWrite(half, options: WriteOptions(mode: .truncate))
            try await sink.write(content.prefix(100_000))
            await sink.abort()
            let new = Data("new".utf8)
            if server.key == TestServer.ftpProFTPD.key {
                // Version 1.3.9g of Alpine leaves the end of a longer file behind the new content, and says `226`.
                await expect(.connectionLost) {
                    try await files.writeFile(half, new, options: WriteOptions(mode: .truncate))
                }
                try await files.remove(half)
            }
            try await files.writeFile(half, new, options: WriteOptions(mode: .truncate, expectedSize: 3))
            await expect(.alreadyExists(file)) { try await files.rename(half, to: file, overwrite: false) }
            try await files.rename(half, to: file, overwrite: true)
            #expect(try await files.readAll(file) == Data("new".utf8))
            await expect(.notFound(half)) { _ = try await files.stat(half, followSymlinks: true) }
            await expect(.notFound(half)) { _ = try await files.openRead(half, offset: 0) }
            await expect(.notFound(half)) { _ = try await files.entries(half) }

            let time = Timestamp(seconds: 1_577_836_800, nanoseconds: 0, precision: .second, zoneKnown: true)
            if files.capabilities(at: file).setModified {
                try await files.setAttributes(file, AttributeChanges(modified: time))
                #expect(try await files.stat(file, followSymlinks: true).modified?.seconds == time.seconds)
            }
            if files.capabilities(at: file).posixPermissions {
                try await files.setAttributes(file, AttributeChanges(permissions: 0o640))
                #expect(try await files.stat(file, followSymlinks: true).permissions?.mode == 0o640)
            }

            let inner = try folder.appending(".inner é")
            try await files.createDirectory(inner)
            #expect(try await files.entries(folder).contains { $0.name == inner.components.last && $0.isHidden })
            #expect(try await files.stat(inner, followSymlinks: true).kind == .directory)
            await expect(.alreadyExists(inner)) { try await files.createDirectory(inner) }
            await expect(.isADirectory(inner)) { _ = try await files.openRead(inner, offset: 0) }
            await expect(.isADirectory(inner)) { try await files.writeFile(inner, Data()) }
            await expect(.isADirectory(inner)) {
                try await files.writeFile(inner, Data(), options: WriteOptions(mode: .truncate))
            }
            await expect(.isADirectory(inner)) { try await files.rename(file, to: inner, overwrite: true) }
            let empty = try inner.appending("empty")
            try await files.writeFile(empty, Data(), options: WriteOptions(mode: .create, expectedSize: 0))
            #expect(try await files.readAll(empty) == Data())
            await expect(.directoryNotEmpty(inner)) { try await files.remove(inner) }
            let moved = try folder.appending("moved")
            try await files.rename(inner, to: moved, overwrite: false)
            #expect(try await files.entries(moved).map(\.name.display) == ["empty"])

            let lost = try folder.appending("no").appending("x")
            await expect(.notFound(lost)) { try await files.writeFile(lost, Data()) }
            await expect(.notFound(lost)) { try await files.createDirectory(lost) }
            await expect(.notFound(lost)) { try await files.remove(lost) }
            await expect(.notFound(lost)) { try await files.rename(lost, to: file, overwrite: true) }
            await expect(.notFound(lost)) { try await files.rename(file, to: lost, overwrite: false) }
            let denied = try home.appending("denied")
            await expect(.permissionDenied(try denied.appending("file"))) {
                _ = try await files.openRead(denied.appending("file"), offset: 0)
            }
            await expect(.permissionDenied(try denied.appending("directory"))) {
                _ = try await files.entries(denied.appending("directory"))
            }

            try await files.remove(moved.appending("empty"))
            try await files.remove(moved)
            await expect(.notFound(moved)) { try await files.remove(moved) }
        }
    }

    /// Makes a folder in `scratch` and removes it at the end.
    private func inFolder(
        of files: FTPFileSystem,
        _ body: (_ files: FTPFileSystem, _ home: VFSPath, _ folder: VFSPath) async throws -> Void
    ) async throws {
        let home = path(String(decoding: try #require(files.session.home), as: UTF8.self))
        let folder = try home.appending("scratch").appending("basics-\(UUID().uuidString)")
        try await files.createDirectory(folder)
        try await withCleanup {
            try await body(files, home, folder)
        } cleanup: {
            try await files.removeTree(folder)
            await files.disconnect()
        }
    }
}

/// As `user`, without one as the user of the test servers. TLS trusts their test authority.
func connect(
    _ server: TestServer, secure: ConnectionProtocol = .ftp, newestVersion: TLSVersion? = nil,
    reusesTLSSession: Bool = true, user: (name: String, password: String)? = nil,
    limits: FTPTimeLimits = FTPTimeLimits()
) async throws -> FTPSession {
    let endpoint = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
    var spec = ConnectionSpec(protocol: secure, host: String(endpoint[0]))
    spec.port = UInt16(endpoint[1])
    spec.user = user?.name ?? TestEndpoints.user
    let password = try #require(user?.password ?? TestEndpoints.password)
    let authority = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR")) + "/ca.pem"
    return try await FTPSession.connect(
        to: spec,
        makeTLSConfiguration: {
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.trustRoots = .file(authority)
            configuration.maximumTLSVersion = newestVersion
            return configuration
        },
        needCredential: { _ in Secret(bytes: password.utf8) }, limits: limits, reusesTLSSession: reusesTLSSession)
}

func fileSystem(
    _ server: TestServer, secure: ConnectionProtocol = .ftp, id: FileSystemID = .connection(UUID()),
    reusesTLSSession: Bool = true, user: (name: String, password: String)? = nil,
    limits: FTPTimeLimits = FTPTimeLimits()
) async throws -> FTPFileSystem {
    let session = try await connect(
        server, secure: secure, reusesTLSSession: reusesTLSSession, user: user, limits: limits)
    return FTPFileSystem(id: id, session: session)
}
