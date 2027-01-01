import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// The conformance suite of `testing.md` section 4.2, against each server. Serialised for its run time, and because the
/// servers are shared.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Integration_SFTP_Conformance {
    @Test(.requires(.sshMain), arguments: Conformance.checks)
    func sshdMain(_ check: ConformanceCheck) async throws { try await verify(check, .main) }

    @Test(.requires(.sshChroot), arguments: Conformance.checks)
    func sshdChroot(_ check: ConformanceCheck) async throws { try await verify(check, .chroot) }

    @Test(.requires(.sshSFTPGo), arguments: Conformance.checks)
    func sftpgo(_ check: ConformanceCheck) async throws { try await verify(check, .sftpgo) }

    /// With the reason that each check gives.
    private static let skipped = [
        "C34": "the file system is writable", "C45": "the sink does not publish atomically, so C18 applies",
    ]

    private func verify(_ check: ConformanceCheck, _ server: Server) async throws {
        if TestEndpoints.isNative, let reason = server.nativeDifferences[check.id] { try Test.cancel("\(reason)") }
        let id = FileSystemID.connection(UUID())
        try await withSFTPFileSystem(on: server.endpoint, id: id) { files in
            #expect(files.capabilities(at: .root) == server.capabilities)
            let expected = Self.skipped[check.id].map { ConformanceOutcome.skipped($0) } ?? .passed
            let subject = try server.subject(for: check, id, files)
            #expect(await check.verify(subject) == expected)
        }
    }
}

/// What a server does differently (`testing.md` section 4.2).
private struct Server {
    let endpoint: TestServer
    /// Offers `posix-rename@openssh.com` and `copy-data`.
    var hasOpenSSHExtensions = true
    var refusedNames: Set<FileName> = []
    /// Shows links, and refuses to make one.
    var refusesToMakeLinks = false
    /// What READLINK gives for a link of the seed directory.
    var seedLinkTarget: @Sendable (String) -> String = { $0 }
    /// The checks that the server cannot pass as a program of the Mac, with the reasons.
    var nativeDifferences = [
        "C33": "the volume of the Mac does not tell names apart by their case, and SFTP cannot say so"
    ]

    static let main = Server(endpoint: .sshMain)
    static let chroot = Server(endpoint: .sshChroot)
    /// Takes a backslash for a slash, and gives the target of a link as a path from its root.
    static let sftpgo: Server = {
        var server = Server(
            endpoint: .sshSFTPGo, hasOpenSSHExtensions: false,
            refusedNames: [FileName(raw: Data("back\\slash".utf8))], refusesToMakeLinks: true,
            seedLinkTarget: { "/seed/\($0)" })
        server.nativeDifferences["C09"] = "SFTPGo 2.7.6 answers LSTAT of a link to itself with a failure"
        return server
    }()

    var capabilities: Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: hasOpenSSHExtensions,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: hasOpenSSHExtensions,
            checksums: [], setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true,
            trash: false, freeSpace: true, maxConcurrentOperations: 8, readOnly: false, limited: false)
    }

    /// What `makeName` does. The servers keep the bytes of a name, which C32 checks.
    private static let composed: @Sendable (FileName) -> FileName = {
        FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8))
    }

    func subject(for check: ConformanceCheck, _ id: FileSystemID, _ files: SFTPFileSystem) throws
        -> ConformanceSubject
    {
        let home = try files.session.loginFolder
        let denied = try home.appending("denied")
        var subject = ConformanceSubject(
            name: endpoint.name, id: id, scratch: try home.appending("scratch"), seed: try home.appending("seed"),
            deniedFile: try denied.appending("file"), deniedDirectory: try denied.appending("directory"),
            refusedNames: refusedNames, refusesToMakeLinks: refusesToMakeLinks, seedLinkTarget: seedLinkTarget,
            connectErrors: .init(
                unresolvableHost: { try await Self.connect(host: "cfm-test.invalid", port: 22) },
                closedPort: { try await Self.connect(host: "127.0.0.1", port: 1) }),
            connect: { files })
        if check.id == "C41" { subject.normalise = Self.composed }
        return subject
    }

    private static func connect(host: String, port: UInt16) async throws {
        try await SFTPTestConnection.open(host: host, port: port).close()
    }
}

/// A link has no time and no permissions of its own that SFTP could set, and a server may apply the change to its target
/// (`protocols.md` section 4.3).
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(1)))
struct Integration_SFTP_Links {
    @Test(.requires(.sshMain)) func sshdMain() async throws { try await madeLinks(.sshMain) }

    @Test(.requires(.sshChroot)) func sshdChroot() async throws { try await madeLinks(.sshChroot) }

    /// The server makes no links, so these are the ones of the seed directory.
    @Test(.requires(.sshSFTPGo)) func sftpgo() async throws {
        try await withFolder(on: .sshSFTPGo) { files, folder in
            let seed = try files.session.loginFolder.appending("seed")
            // The native version cannot look at a link to itself.
            let links = ["link-good", "link-dangling"] + (TestEndpoints.isNative ? [] : ["link-loop"])
            try await requireRefused(
                files, links: links.map { try seed.appending($0) },
                targets: [seed.appending("size-1")])
            try await requireSettable(files, folder.appending("plain"))
        }
    }

    private func madeLinks(_ server: TestServer) async throws {
        try await withFolder(on: server) { files, folder in
            let (file, directory) = (try folder.appending("file"), try folder.appending("directory"))
            try await files.writeFile(file, Data([1]))
            try await files.createDirectory(directory)
            let links = try ["file", "directory", "missing"].map { (try folder.appending("link-to-\($0)"), $0) }
            for (link, target) in links { try await files.createSymlink(at: link, target: target) }
            try await requireRefused(files, links: links.map(\.0), targets: [file, directory])
            try await requireSettable(files, folder.appending("plain"))
        }
    }

    private func withFolder(
        on server: TestServer, _ body: (SFTPFileSystem, VFSPath) async throws -> Void
    ) async throws {
        try await withSFTPFileSystem(on: server, id: .connection(UUID())) { files in
            let folder = try files.session.loginFolder.appending("scratch").appending("links-\(UUID().uuidString)")
            try await files.createDirectory(folder)
            try await withCleanup {
                try await body(files, folder)
            } cleanup: {
                try await files.removeTree(folder)
            }
        }
    }

    /// 2001-02-03 04:05:06 UTC
    private let modified = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)

    /// Neither the links nor what they lead to changes.
    private func requireRefused(_ files: SFTPFileSystem, links: [VFSPath], targets: [VFSPath]) async throws {
        func state() async throws -> [Entry] {
            var entries: [Entry] = []
            for path in links + targets { entries.append(try await files.stat(path, followSymlinks: false)) }
            return entries
        }
        let before = try await state()
        #expect(before.prefix(links.count).allSatisfy { $0.kind == .symlink })
        for link in links {
            await #expect(throws: VFSError.unsupported(operation: "modified"), "\(link)") {
                try await files.setAttributes(link, AttributeChanges(modified: modified))
            }
            await #expect(throws: VFSError.unsupported(operation: "permissions"), "\(link)") {
                try await files.setAttributes(link, AttributeChanges(permissions: 0o700))
            }
        }
        #expect(try await state() == before)
    }

    private func requireSettable(_ files: SFTPFileSystem, _ plain: VFSPath) async throws {
        try await files.writeFile(plain, Data([1]))
        try await files.setAttributes(plain, AttributeChanges(modified: modified))
        try await files.setAttributes(plain, AttributeChanges(permissions: 0o700))
        let changed = try await files.stat(plain, followSymlinks: false)
        #expect(changed.modified?.seconds == modified.seconds)
        #expect(changed.permissions.map { $0.mode & 0o7777 } == 0o700)
    }
}
