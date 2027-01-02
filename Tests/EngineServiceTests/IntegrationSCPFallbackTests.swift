import EngineProtocol
import Foundation
import SSHTransport
import TestSupport
import Testing
import VFS

@testable import EngineService

/// An SFTP connection to a server without SFTP becomes one of legacy SCP, detected as protocols.md section 4.2 step 1
/// says. With the factory of the engine, on the test's own settings. Serialised, because Dropbear takes only a few
/// connections at a time that have not logged in.
@Suite(.tags(.ssh), .serialized, .timeLimit(.minutes(2)))
struct Integration_SCP_Fallback {
    @Test(.requires(.sshNoSFTP)) func sshdNoSFTP() async throws { try await fallsBack(on: .sshNoSFTP) }

    @Test(.requires(.sshDropbear)) func dropbear() async throws { try await fallsBack(on: .sshDropbear) }

    /// The first connection logs in twice (gap 15); the engine remembers the server, and the next logs in once.
    private func fallsBack(on server: TestServer) async throws {
        try await withSSHPool(legacyHarness(on: server)) { test in
            try await test.connect().value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions == 2)
            #expect(test.hostKeyQuestions == 1)
            #expect(try await listsTheHome(test))

            await test.disconnect()
            try await test.connect().value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions == 3)
        }
    }

    @Test(.requires(.sshNoSFTP)) func withoutTheSwitchTheConnectionIsUnsupported() async throws {
        let test = try legacyHarness(on: .sshNoSFTP) { $0.options = .sftp(sftp($0) { $0.fallBackToSCP = false }) }
        try await withSSHPool(test) { test in
            await #expect(throws: VFSError.unsupported(operation: "sftp subsystem")) { try await test.connect().value }
        }
    }

    /// A connection of type SCP cannot ask each time; the fallback of one that does still asks for the password.
    @Test(.requires(.sshNoSFTP)) func aConnectionThatAsksEachTimeFallsBack() async throws {
        let test = try legacyHarness(on: .sshNoSFTP) {
            $0.options = .sftp(sftp($0) { $0.ssh.authentication = .askEachTime })
        }
        try await withSSHPool(test) { test in
            try await test.connect().value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions == 2)
        }
    }

    /// Turning the switch off after a fallback fails although the engine remembers the server; another change to the
    /// login forgets it, so that the connection is tried with SFTP again.
    @Test(.requires(.sshNoSFTP)) func aChangeOfTheSettingsForgetsTheFallback() async throws {
        try await withSSHPool(legacyHarness(on: .sshNoSFTP)) { test in
            try await test.connect().value
            #expect(test.passwordQuestions == 2)
            await test.disconnect()

            var off = test.spec
            off.options = .sftp(sftp(off) { $0.fallBackToSCP = false })
            await #expect(throws: VFSError.unsupported(operation: "sftp subsystem")) {
                try await test.connect(off).value
            }
            await test.disconnect()

            var changed = test.spec
            changed.options = .sftp(sftp(changed) { $0.fsyncAfterUpload = true })
            let before = test.passwordQuestions
            try await test.connect(changed).value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions - before == 2)
        }
    }

    @Test(.requires(.sshMain)) func aServerWithSFTPStaysSFTP() async throws {
        try await withSSHPool(legacyHarness(on: .sshMain)) { test in
            try await test.connect().value
            #expect(try await !isLimited(test))
            #expect(test.passwordQuestions == 1)
        }
    }

    @Test(.requires(.sshNoSFTP)) func aConnectionOfTypeSCPLogsInOnce() async throws {
        let test = try legacyHarness(on: .sshNoSFTP) { spec in
            guard let ssh = spec.options.ssh else { return }
            spec.protocol = .scp
            spec.options = .scp(ssh)
        }
        try await withSSHPool(test) { test in
            try await test.connect().value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions == 1)
            #expect(try await listsTheHome(test))
        }
    }
}

/// The fallback over a connection with a round trip of 200 ms, where the server's refusal of the `sftp` channel comes
/// after `ssh -O check` has answered (protocols.md section 4.2, step 1). Only toxiproxy is reset afterwards.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshNoSFTP),
    FaultResetTrait(cleanups: [{ try await #require(Toxiproxy.current).reset() }]))
struct Fault_SCP_Fallback {
    @Test func aSlowServerWithoutSFTPFallsBack() async throws {
        try await slowDown("sshd-nosftp")
        try await withSSHPool(legacyHarness(on: .sshNoSFTP)) { test in
            try await test.connect().value
            #expect(try await isLimited(test))
            #expect(test.passwordQuestions == 2)
            #expect(try await listsTheHome(test))
        }
    }

    @Test(.requires(.sshMain)) func aSlowServerWithSFTPStaysSFTP() async throws {
        try await slowDown("sshd-main")
        try await withSSHPool(legacyHarness(on: .sshMain)) { test in
            try await test.connect().value
            #expect(try await !isLimited(test))
            #expect(test.passwordQuestions == 1)
        }
    }

    /// A round trip of 200 ms.
    private func slowDown(_ proxy: String) async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        for direction in [Toxic.Direction.upstream, .downstream] {
            try await toxiproxy.add(.latency(.milliseconds(100), direction), to: proxy)
        }
    }
}

// MARK: Helpers

/// With the fallback to SCP that the engine has.
func legacyHarness(
    on server: TestServer, adjust: @escaping @Sendable (inout ConnectionSpec) -> Void = { _ in }
) throws -> SSHPoolHarness {
    let parts = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
    let links = SFTPLinks { spec, settings, _ in
        SSHProcessTransport(settings: settings, connection: spec.id, peerCheck: .none)
    }
    let registry = BackendRegistry()
    registry.register(.sftp, links.makeLink)
    registry.register(.scp, links.makeLegacyLink)
    var options = SSHPoolHarness.Options()
    options.makeLink = { try registry.makeLink(for: $0, $1) }
    options.adjustSpec = adjust
    return try SSHPoolHarness(
        host: String(parts[0]), port: try #require(UInt16(parts[1])), user: try #require(TestEndpoints.user),
        password: try #require(TestEndpoints.password), options: options)
}

private func isLimited(_ test: SSHPoolHarness) async throws -> Bool {
    try await test.pools.fileSystem(test.spec.id).capabilities(at: .root).limited
}

private func listsTheHome(_ test: SSHPoolHarness) async throws -> Bool {
    let files = try await test.pools.fileSystem(test.spec.id)
    var names: [String] = []
    for try await batch in files.list(try DiskFileSystem.path("/home/test")) { names += batch.map(\.name.display) }
    return names.contains("seed")
}

/// The SFTP options of `spec`, changed.
private func sftp(_ spec: ConnectionSpec, _ change: (inout SFTPOptions) -> Void) -> SFTPOptions {
    var options = if case .sftp(let options) = spec.options { options } else { SFTPOptions() }
    change(&options)
    return options
}
