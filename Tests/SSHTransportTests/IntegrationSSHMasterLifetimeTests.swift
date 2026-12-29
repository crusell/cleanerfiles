import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// What is left of a connection when the process that holds it is gone, as when the engine crashes. Such a process is
/// an exit test. The remote `sleep 60` runs on in the container.
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .requires(.sshBastion), .timeLimit(.minutes(2)),
    .serverEvidence("sshd-main", "sshd-bastion", "sshd-inner"))
struct Integration_SSH_MasterLifetime {
    @Test(arguments: Route.allCases)
    func nothingIsLeftAfterSIGKILLWithAnOpenSFTPChannel(route: Route) async throws {
        try await withRoot { root in
            await #expect(processExitsWith: .signal(SIGKILL)) { [root = root as String, route] in
                try await Holder.run(root, route, .sftp) { kill(getpid(), SIGKILL) }
            }
            let holder = try Holder(root)
            let end = holder.death + .seconds(1)
            #expect(await hasEnded(-holder.master, by: end))
            #expect(await hasEnded(-holder.client, by: end))
            #expect(try await runningProcesses(under: root) == [])
        }
    }

    @Test(arguments: Route.allCases)
    func nothingIsLeftAfterAnExitWithoutDisconnect(route: Route) async throws {
        try await withRoot { root in
            await #expect(processExitsWith: .success) { [root = root as String, route] in
                try await Holder.run(root, route, .sftp) { exit(EXIT_SUCCESS) }
            }
            let holder = try Holder(root)
            let end = holder.death + .seconds(1)
            #expect(await hasEnded(-holder.master, by: end))
            #expect(await hasEnded(-holder.client, by: end))
            #expect(try await runningProcesses(under: root) == [])
        }
    }

    /// The master waits for a remote command that does not care about the end of its input.
    @Test(arguments: Route.allCases)
    func aMasterThatStaysEndsWithTheNextStart(route: Route) async throws {
        try await withRoot { root in
            await #expect(processExitsWith: .signal(SIGKILL)) { [root = root as String, route] in
                try await Holder.run(root, route, .sleep) { kill(getpid(), SIGKILL) }
            }
            let holder = try Holder(root)
            try await Task.sleep(until: holder.death + .seconds(2))
            #expect(!hasEnded(holder.master))
            let group = try await runningProcesses(under: root).filter { $0.group == holder.master }
            #expect(group.count == route.processesInGroup, "\(group)")

            await SSHStaleMasters.end(in: "\(root)/run")
            let end = ContinuousClock.now + .seconds(1)
            #expect(await hasEnded(-holder.master, by: end))
            #expect(await hasEnded(-holder.client, by: end))
            #expect(try await runningProcesses(under: root) == [])
        }
    }

    /// Ends what a failed test has left, and removes the folder.
    private func withRoot(_ body: (String) async throws -> Void) async throws {
        let root = SSHTestConnection.newRoot()
        try await withCleanup {
            try await body(root)
        } cleanup: {
            defer { try? FileManager.default.removeItem(atPath: root) }
            guard let holder = try? Holder(root) else { return }
            // Only while the recorded id still belongs to an `ssh` of this test.
            for process in try await runningProcesses(under: root)
            where [holder.master, holder.client].contains(process.group) {
                kill(process.pid, SIGKILL)
            }
        }
    }
}

/// What the process that holds a connection tells the test about it.
private struct Holder: Codable {
    enum Channel: String { case sftp, sleep }

    let master: pid_t
    let client: pid_t
    /// The clock is the same for all processes.
    let death: ContinuousClock.Instant

    init(_ root: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(filePath: "\(root)/holder")))
    }

    private init(master: pid_t, client: pid_t) {
        self.master = master
        self.client = client
        death = .now
    }

    /// Logs in, opens a channel, leaves the ids in the folder and calls `die`, which ends the process.
    static func run(_ root: String, _ route: Route, _ kind: Channel, die: () -> Void) async throws {
        let test = try SSHTestConnection(root: root)
        try await test.transport.connect(route.spec(), prompts: answering(try #require(TestEndpoints.password)))
        let channel: any SSHChannel
        switch kind {
        case .sftp:
            channel = try await test.transport.openSubsystem("sftp")
            try await channel.startSFTP()
        case .sleep:
            channel = try await test.transport.openExec("echo in; sleep 60")
            #expect(try await channel.read(exactly: 3) == Data("in\n".utf8))
        }
        let running = try await test.processes()
        #expect(running.count == route.processesInGroup + 1, "\(running)")
        let holder = Holder(
            master: try #require(await test.transport.masterPID), client: try processID(of: channel))
        try JSONEncoder().encode(holder).write(to: URL(filePath: "\(root)/holder"))
        die()
        // Another thread may take the signal. This one must not get to the end meanwhile, where the transport ends `ssh`.
        try await Task.sleep(for: .seconds(60))
        withExtendedLifetime((test, channel)) {}
    }
}
