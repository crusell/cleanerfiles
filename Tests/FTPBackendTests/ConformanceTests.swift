import Foundation
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// In that suite, because the tests of one server share its four passive ports and must not run beside each other. Other
/// test targets run before or after this one.
extension Integration_FTP_Basics {
    /// The conformance suite of `testing.md` section 4.2, against each server.
    @Suite
    struct Integration_FTP_Conformance {
        @Test(.requires(.ftpMain), arguments: Conformance.checks)
        func vsftpd(_ check: ConformanceCheck) async throws { try await verify(check, Server(endpoint: .ftpMain)) }

        @Test(.requires(.ftpTLS13), arguments: Conformance.checks)
        func vsftpdTLS13(_ check: ConformanceCheck) async throws {
            try await verify(check, Server(endpoint: .ftpTLS13, secure: .ftpsExplicit))
        }

        @Test(.requires(.ftpsImplicit), arguments: Conformance.checks)
        func vsftpdImplicit(_ check: ConformanceCheck) async throws {
            try await verify(check, Server(endpoint: .ftpsImplicit, secure: .ftpsImplicit))
        }

        @Test(.requires(.ftpLegacy), arguments: Conformance.checks)
        func vsftpdLegacy(_ check: ConformanceCheck) async throws {
            try await verify(check, Server(endpoint: .ftpLegacy))
        }

        @Test(.requires(.ftpBadPASV), arguments: Conformance.checks)
        func vsftpdBadPASV(_ check: ConformanceCheck) async throws {
            try await verify(check, Server(endpoint: .ftpBadPASV))
        }

        @Test(.requires(.ftpSFTPGo), arguments: Conformance.checks)
        func sftpgo(_ check: ConformanceCheck) async throws { try await verify(check, .sftpgo) }

        /// With the reason that each check gives.
        private static let skipped = [
            "C09": "no symlinks", "C25": "no symlinks", "C34": "the file system is writable",
            "C45": "the sink does not publish atomically, so C18 applies",
        ]

        private func verify(_ check: ConformanceCheck, _ server: Server) async throws {
            let id = FileSystemID.connection(UUID())
            let files = try await fileSystem(server.endpoint, secure: server.secure, id: id)
            try await withCleanup {
                #expect(files.capabilities(at: .root) == server.capabilities)
                let expected = Self.skipped[check.id].map { ConformanceOutcome.skipped($0) } ?? .passed
                let subject = try server.subject(for: check, id, files)
                #expect(await check.verify(subject) == expected)
            } cleanup: {
                await files.disconnect()
            }
        }
    }
}

/// What a server does differently (`testing.md` section 4.2).
private struct Server {
    let endpoint: TestServer
    var secure: ConnectionProtocol = .ftp
    var hasMFMT = false
    var posixPermissions = true
    /// The links of the seed tree that it lists as files.
    var links: Set<String> = []
    var refusedNames: Set<FileName> = []

    /// Takes a backslash for a slash.
    static let sftpgo = Server(
        endpoint: .ftpSFTPGo, hasMFMT: true, posixPermissions: false,
        links: ["link-good", "link-dangling", "link-loop"], refusedNames: [FileName(raw: Data("back\\slash".utf8))])

    var capabilities: Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: hasMFMT, setModified: hasMFMT, posixPermissions: posixPermissions, symlinks: false,
            trash: false, freeSpace: false, maxConcurrentOperations: 1, readOnly: false, limited: false)
    }

    /// What `makeName` does. The servers keep the bytes of a name, which C32 checks.
    private static let composed: @Sendable (FileName) -> FileName = {
        FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8))
    }

    func subject(for check: ConformanceCheck, _ id: FileSystemID, _ files: FTPFileSystem) throws -> ConformanceSubject {
        let home = path(String(decoding: try #require(files.session.home), as: UTF8.self))
        let denied = try home.appending("denied")
        var subject = ConformanceSubject(
            name: endpoint.name, id: id, scratch: try home.appending("scratch"), seed: try home.appending("seed"),
            deniedFile: try denied.appending("file"), deniedDirectory: try denied.appending("directory"),
            refusedNames: refusedNames, connect: { files })
        if check.id == "C41" { subject.normalise = Self.composed }
        // FTP shows links and cannot create them.
        subject.isCompanion = { [links] in $0.kind == .symlink || links.contains($0.name.display) }
        subject.connectErrors = .init(
            unresolvableHost: { _ = try await transferSession(host: "cfm-test.invalid", port: 21) },
            closedPort: { _ = try await transferSession(port: 1) })
        return subject
    }
}
