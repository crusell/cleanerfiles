import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import FTPBackend

extension Fault_FTP_RateLimit {
    /// The same with vsftpd 3.0.5 and `max_per_ip=2`: a second vsftpd in the container of `vsftpd-legacy`, to which its
    /// proxy leads. It counts per address, and to it every client comes from toxiproxy.
    @Suite(.serialized, .requires(.ftpLegacy), .faultReset, .serverEvidence("vsftpd-legacy"))
    struct WithVsftpd {
        private static let service = "vsftpd-legacy"

        @Test func theThirdConnectionLowersTheLimit() async throws {
            try await withLimitedServer { harness in
                let id = FileSystemID.connection(harness.spec.id)
                try await harness.connect().value
                let first = try await harness.pools.openTransferSession(id)
                #expect(harness.status.transferSlots == 4)
                await #expect(throws: VFSError.serverBusy()) { _ = try await harness.pools.openTransferSession(id) }
                #expect(harness.status.transferSlots == 1)
                _ = try await first.fileSystem.stat(.root, followSymlinks: false)
                await first.close()
                try await expectUndisturbed(harness)
            }
        }

        @Test func aJobGoesOnWithOneTransferSession() async throws {
            let contents = Dictionary(
                uniqueKeysWithValues: (0..<8).map {
                    ("f\($0)", SeededContent(seed: UInt64(80 + $0)).bytes(at: 0, count: 20_000))
                })
            try await withPoolFolder(on: .ftpLegacy) { folder in
                try await withLimitedServer { harness in
                    for (name, content) in contents { try await harness.local.writeFile(.named(name), content) }
                    try await harness.connect().value
                    let run = try await harness.copy(contents.keys.sorted(), to: folder)
                    #expect(!run.refusals.isEmpty && run.refusals.allSatisfy { $0 == .serverBusy() }, "\(run)")
                    #expect(run.failures == [])
                    #expect(run.states.last == .completed)
                    #expect(
                        !run.states.contains { [.failed, .completedWithErrors, .waitingForConnection].contains($0) })
                    #expect(harness.status.transferSlots == 1)
                    try await expectUndisturbed(harness)
                }
                // The limited server would count this session too.
                try await outsideThePool(.ftpLegacy) { files async throws in
                    #expect(try await Set(files.entries(folder).map(\.name.display)) == Set(contents.keys))
                    for (name, content) in contents {
                        #expect(try await files.readAll(folder.appending(name)) == content, "\(name)")
                    }
                }
            }
        }

        private func expectUndisturbed(_ harness: FTPPoolHarness) async throws {
            try await harness.look()
            #expect(harness.states == [.connecting, .connected])
            #expect(harness.links == 1)
            #expect(harness.passwordQuestions == 1)
        }

        /// The server takes the settings of the first one; those after `-o` come on top. Only its own process is ended.
        private func withLimitedServer(_ body: (FTPPoolHarness) async throws -> Void) async throws {
            let stack = try ComposeStack()
            // A run that was broken off can have left its server.
            let ports = Recorder<Int>()
            try await waitUntil {
                let port = Int.random(in: 2200..<3000)
                guard try await Self.processes(of: port) == 0 else { return false }
                ports.append(port)
                return true
            }
            let port = try #require(ports.values.first)
            let output = try await stack.exec(
                Self.service,
                [
                    "sh", "-c",
                    "vsftpd /etc/vsftpd/vsftpd.conf -olisten_port=\(port) -omax_per_ip=2 </dev/null >/dev/null 2>&1 & echo $!",
                ])
            let pid = try #require(Int(output.trimmingCharacters(in: .whitespacesAndNewlines)), "\(output)")
            try await withCleanup {
                try await #require(Toxiproxy.current).withUpstream(
                    "\(Self.service):\(port)", restoring: "\(Self.service):21", of: Self.service
                ) {
                    let harness = try FTPPoolHarness(
                        spec: .ftp(.ftpLegacy), setup: FTPTestLink.Setup(limits: FTPTimeLimits()))
                    harness.answerPasswords(with: try #require(TestEndpoints.password))
                    try await withCleanup {
                        // It may need a moment until it listens.
                        try await waitUntil { (try? await outsideThePool(.ftpLegacy) { _ in }) != nil }
                        // And until it no longer counts that session.
                        try await waitUntil { try await Self.processes(of: port) == 1 }
                        try await body(harness)
                    } cleanup: {
                        await harness.close()
                    }
                }
            } cleanup: {
                // Fails if that is no longer the process that was started here.
                try await stack.exec(
                    Self.service, ["sh", "-c", "grep -q listen_port=\(port) /proc/\(pid)/cmdline && kill \(pid)"])
                try await waitUntil { try await Self.processes(of: port) == 0 }
            }
        }

        /// The server itself and at least one for each of its sessions.
        private static func processes(of port: Int) async throws -> Int {
            try await ComposeStack().exec(service, ["ps", "-o", "args"]).split(separator: "\n")
                .count { $0.contains("listen_port=\(port)") }
        }
    }
}
