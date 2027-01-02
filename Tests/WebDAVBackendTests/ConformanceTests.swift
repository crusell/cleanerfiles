import Foundation
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// The conformance suite of `testing.md` section 4.2, against each server. Serialised, because some checks demand a return
/// within a second.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct Integration_WebDAV_Conformance {
    @Test(.requires(.davApache), arguments: Conformance.checks)
    func httpd(_ check: ConformanceCheck) async throws { try await verify(check, .httpd) }

    @Test(.requires(.davNginx), arguments: Conformance.checks)
    func nginx(_ check: ConformanceCheck) async throws { try await verify(check, .nginx) }

    @Test(.requires(.davHacdias), arguments: Conformance.checks)
    func hacdias(_ check: ConformanceCheck) async throws { try await verify(check, .hacdias) }

    @Test(.requires(.davSFTPGo), arguments: Conformance.checks)
    func sftpgo(_ check: ConformanceCheck) async throws { try await verify(check, .sftpgo) }

    /// With the reason that each check gives.
    private static let skipped = [
        "C09": "no symlinks", "C25": "no symlinks", "C34": "the file system is writable",
        "C45": "the sink does not publish atomically, so C18 applies",
    ]

    private func verify(_ check: ConformanceCheck, _ server: Server) async throws {
        if TestEndpoints.isNative, check.id == "C33" {
            try Test.cancel("the volume of the Mac does not tell names apart by their case, and WebDAV cannot say so")
        }
        let id = FileSystemID.connection(UUID())
        let files = try await connect(server.endpoint, id: id)
        defer { files.disconnect() }
        #expect(files.capabilities(at: .root) == Server.capabilities)
        var skipped = Self.skipped
        if server.deniedFile == nil, server.deniedDirectory == nil { skipped["C35"] = "no permissions" }
        let expected = skipped[check.id].map { ConformanceOutcome.skipped($0) } ?? .passed
        #expect(await check.verify(server.subject(for: check, id, files)) == expected)
    }
}

/// What a server does differently (`testing.md` section 4.2).
private struct Server {
    let endpoint: TestServer
    /// The links of the seed tree that it lists as files. WebDAV has no links.
    var links: Set<String> = []
    /// `nil` where the answer does not say that a permission is missing.
    var deniedFile: VFSPath? = path("denied/file")
    var deniedDirectory: VFSPath? = path("denied/directory")
    var refusedNames: Set<FileName> = []

    /// Closes the connection without an answer when it is to list a folder that it may not read.
    static let httpd = Server(endpoint: .davApache, deniedDirectory: nil)
    /// Answers `500` then.
    static let nginx = Server(endpoint: .davNginx, links: ["link-good"], deniedDirectory: nil)
    static let hacdias = Server(endpoint: .davHacdias, links: ["link-good"])
    /// Answers `500` for the file, and for the folder `207` with a text after the XML. Takes a backslash for a slash.
    static let sftpgo = Server(
        endpoint: .davSFTPGo, links: ["link-good", "link-dangling", "link-loop"], deniedFile: nil,
        deniedDirectory: nil, refusedNames: [FileName(raw: Data("back\\slash".utf8))])

    /// Of all four.
    static let capabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
        sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: true, checksums: [],
        setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
        freeSpace: false, maxConcurrentOperations: 4, readOnly: false, limited: false)

    /// What `makeName` does. The servers keep the bytes of a name, which C32 checks.
    private static let composed: @Sendable (FileName) -> FileName = {
        FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8))
    }

    func subject(for check: ConformanceCheck, _ id: FileSystemID, _ files: WebDAVFileSystem) -> ConformanceSubject {
        var subject = ConformanceSubject(
            name: endpoint.name, id: id, scratch: path("scratch"), seed: path("seed"), deniedFile: deniedFile,
            deniedDirectory: deniedDirectory, refusedNames: refusedNames, connect: { files })
        if check.id == "C41" { subject.normalise = Self.composed }
        subject.isCompanion = { [links] in links.contains($0.name.display) }
        subject.connectErrors = .init(
            unresolvableHost: { try await Self.connect(to: "http://cfm-test.invalid/") },
            closedPort: { try await Self.connect(to: "http://127.0.0.1:1/") })
        return subject
    }

    private static func connect(to url: String) async throws {
        let configuration = WebDAVConfiguration(url: URL(string: url)!, user: "demo")
        _ = try await WebDAVFileSystem.connect(configuration, id: .local) { _ in secret("password") }
    }
}
