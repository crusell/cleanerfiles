import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// The shared conformance suite against the servers without SFTP (`testing.md` section 4.2). Serialised, because
/// Dropbear takes only a few connections at a time that have not logged in, and all tests come from one address.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(2)))
struct Integration_SCP_Conformance {
    @Test(.requires(.sshNoSFTP), arguments: Conformance.checks)
    func sshdNoSFTP(_ check: ConformanceCheck) async throws { try await verify(check, on: .sshNoSFTP, listing: .gnu) }

    @Test(.requires(.sshDropbear), arguments: Conformance.checks)
    func dropbear(_ check: ConformanceCheck) async throws {
        try await verify(check, on: .sshDropbear, listing: .busybox)
    }

    /// With the reason that each check gives.
    private static let skipped = [
        "C34": "the file system is writable", "C45": "the sink does not publish atomically, so C18 applies",
    ]

    private func verify(_ check: ConformanceCheck, on server: TestServer, listing: ListingVariant) async throws {
        let id = FileSystemID.connection(UUID())
        try await withSCPFileSystem(on: server, id: id) { files in
            #expect(files.probe.listing == listing)
            #expect(files.capabilities(at: .root) == SCPFileSystem.capabilities(hasFreeSpace: true))
            let home = files.home
            let denied = try home.appending("denied")
            var subject = ConformanceSubject(
                name: server.name, id: id, scratch: try home.appending("scratch"), seed: try home.appending("seed"),
                deniedFile: try denied.appending("file"), deniedDirectory: try denied.appending("directory"),
                connectErrors: .init(
                    unresolvableHost: { try await Self.connect(host: "cfm-test.invalid", port: 22) },
                    closedPort: { try await Self.connect(host: "127.0.0.1", port: 1) }),
                connect: { files })
            if check.id == "C41" {
                subject.normalise = { FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8)) }
            }
            let expected = Self.skipped[check.id].map { ConformanceOutcome.skipped($0) } ?? .passed
            #expect(await check.verify(subject) == expected)
        }
    }

    private static func connect(host: String, port: UInt16) async throws {
        try await SCPTestConnection.open(host: host, port: port).close()
    }
}
