import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// How fast a login, a channel and a connection end, and that no process is left. `withSSHTestConnection` checks the
/// latter once more after every test.
extension Integration_SSH_Auth {
    enum LoginStage: CaseIterable {
        /// Before any answer of the server.
        case silentServer
        case hostKey
        case hostKeyOfTheJumpHost
        case password
        case passwordOfTheJumpHost
        case passwordBehindTheJumpHost
    }

    // MARK: A login

    /// The handler never answers, not even when it is cancelled.
    @Test(.requires(.sshBastion), arguments: LoginStage.allCases, [true, false])
    func cancellingALoginEndsItsProcesses(stage: LoginStage, byDisconnect: Bool) async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        let password = try #require(TestEndpoints.password)
        let held = Recorder<CheckedContinuation<Void, Never>>()
        defer { for question in held.values { question.resume() } }
        let (opened, continuation) = AsyncStream.makeStream(of: Void.self)
        let hold: @Sendable () async -> Void = {
            await withCheckedContinuation {
                held.append($0)
                continuation.yield()
            }
        }
        let prompts = ScriptedPrompts(
            reply: { question in
                // The jump host asks first.
                if stage == .passwordBehindTheJumpHost, question != .password { return password }
                await hold()
                return nil
            },
            decide: { _ in
                if stage == .hostKey || stage == .hostKeyOfTheJumpHost { await hold() }
                return .trust
            })
        try await withSSHTestConnection { test in
            let spec: ConnectionSpec =
                switch stage {
                case .silentServer: .ssh(host: "127.0.0.1", port: listener.port)
                case .hostKey, .password: try Route.direct.spec()
                case .hostKeyOfTheJumpHost, .passwordOfTheJumpHost, .passwordBehindTheJumpHost:
                    try Route.jumpHost.spec()
                }
            let login = Task { try await test.transport.connect(spec, prompts: prompts) }
            let master = try await test.startedMaster()
            if stage == .silentServer {
                // The connection stands, but nothing comes.
                try await Task.sleep(for: .milliseconds(200))
            } else {
                for await _ in opened { break }
                #expect(test.askpassSockets.count == 1)
            }
            let group = try await test.processes().filter { $0.group == master }
            #expect(group.count == (spec.options.ssh?.jumpHost == "" ? 1 : 2), "\(group)")

            let end = ContinuousClock.now + .seconds(1)
            if byDisconnect { await test.transport.disconnect() } else { login.cancel() }
            await #expect(throws: VFSError.cancelled) { try await login.value }
            #expect(hasEnded(master))
            #expect(await hasEnded(-master, by: end))
            #expect(ContinuousClock.now < end)
            #expect(test.runtimeFiles == [])
            #expect(await test.transport.masterPID == nil)
            if stage == .hostKey || stage == .hostKeyOfTheJumpHost {
                #expect(prompts.questions == [])
                #expect(try await test.knownHosts.list() == [])
            }
        }
    }

    /// From before the first `ssh -G` until after the login. A new login does not wait for `disconnect()` to return.
    @Test func disconnectAtAnyMomentLeavesNothingInTheWayOfTheNextLogin() async throws {
        let prompts = try password()
        try await withSSHTestConnection { test in
            for delay in [0, 5, 10, 20, 40, 80, 120, 160, 200, 300, 500] {
                let login = Task { try await test.transport.connect(Route.direct.spec(), prompts: prompts) }
                try await Task.sleep(for: .milliseconds(delay))
                let ending = Task { await test.transport.disconnect() }
                switch await login.result {
                case .success:
                    await ending.value
                    // The first one may have come before the login.
                    await test.transport.disconnect()
                case .failure(let error): #expect(error as? VFSError == .cancelled, "after \(delay) ms")
                }
            }
            // The last `disconnect()` may still be on its way.
            await test.transport.disconnect()
            #expect(try await remainingProcesses(under: test.root) == [])
            try await test.transport.connect(Route.direct.spec(), prompts: prompts)
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    /// The `ssh -O check` counts as well. It is stopped, so on Linux, unlike macOS, only SIGKILL ends it.
    @Test func aCancelledLoginWaitsForTheCheckOfTheControlSocket() async throws {
        let server = try LoopbackSocket.listen()
        defer { server.close() }
        try await withSSHTestConnection { test in
            let login = Task {
                try await test.transport.connect(.ssh(host: "127.0.0.1", port: server.port), prompts: ScriptedPrompts())
            }
            let master = try await test.startedMaster()
            // Accepts the check and never answers it.
            let file = try #require(test.runtimeFiles.first { $0.hasPrefix("f") })
            let control = try #require(AskpassSocket.make())
            defer { close(control.descriptor) }
            let bound = AskpassSocket.withAddress("\(test.runtimeDirectory)/c\(file.dropFirst())") {
                bind(control.descriptor, $0, $1)
            }
            try #require(bound == 0 && listen(control.descriptor, 1) == 0)
            let check = try await withDeadline(.seconds(10)) {
                while true {
                    if let check = try await test.processes().first(where: { $0.arguments.contains("-O check") }) {
                        return check.pid
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            kill(check, SIGSTOP)

            let start = ContinuousClock.now
            login.cancel()
            await #expect(throws: VFSError.cancelled) { try await login.value }
            #expect(hasEnded(check))
            #expect(hasEnded(master))
            #expect(ContinuousClock.now - start < .seconds(1))
        }
    }

    // MARK: A channel

    @Test(.requires(.sshBastion), arguments: Route.allCases)
    func closingAChannelWhoseCommandGoesOnTakesLessThanASecond(route: Route) async throws {
        try await withLogin(route) { test in
            let channel = try await test.transport.openExec("echo in; sleep 60")
            #expect(try await channel.read(exactly: 3) == Data("in\n".utf8))
            let process = try processID(of: channel)
            #expect(!hasEnded(process))

            let start = ContinuousClock.now
            #expect(await channel.close() == 255)
            #expect(hasEnded(process))
            #expect(hasEnded(-process))
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    @Test(arguments: ["sftp", "sleep 60"])
    func aCancelledReadEndsItsChannelOnly(service: String) async throws {
        try await withLogin { test in
            let channel: any SSHChannel
            if service == "sftp" {
                channel = try await test.transport.openSubsystem(service)
                try await channel.startSFTP()
                // The extensions, so that the next read waits.
                _ = try await channel.read(upTo: 4096)
            } else {
                channel = try await test.transport.openExec("echo in; \(service)")
                #expect(try await channel.read(exactly: 3) == Data("in\n".utf8))
            }
            let process = try processID(of: channel)
            let reading = Task { try await channel.read(upTo: 1) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(!hasEnded(process))

            let end = ContinuousClock.now + .seconds(1)
            reading.cancel()
            await #expect(throws: VFSError.cancelled) { try await reading.value }
            #expect(await hasEnded(process, by: end))
            #expect(await hasEnded(-process, by: end))
            #expect(await channel.close() == 255)
            #expect(ContinuousClock.now < end)
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    // MARK: The connection

    /// `isClosing`: the channel with `sleep 60` is in the 500 ms of its `close()` when `disconnect()` comes.
    @Test(.requires(.sshBastion), arguments: Route.allCases, [false, true])
    func disconnectEndsEverythingWithinASecond(route: Route, isClosing: Bool) async throws {
        try await withLogin(route) { test in
            let master = try #require(await test.transport.masterPID)
            let sftp = try await test.transport.openSubsystem("sftp")
            try await sftp.startSFTP()
            _ = try await sftp.read(upTo: 4096)
            let reading = Task { try await sftp.read(upTo: 1) }
            let cat = try await test.transport.openExec("echo in; cat")
            #expect(try await cat.read(exactly: 3) == Data("in\n".utf8))
            let sleep = try await test.transport.openExec("echo in; sleep 60")
            #expect(try await sleep.read(exactly: 3) == Data("in\n".utf8))
            let clients = try [sftp, cat, sleep].map(processID(of:))
            let running = try await test.processes()
            #expect(running.count { $0.group == master } == route.processesInGroup, "\(running)")
            #expect(Set(running.map(\.group)) == Set(clients + [master]))
            let closing = isClosing ? Task { await sleep.close() } : nil
            try await Task.sleep(for: .milliseconds(100))
            #expect(!hasEnded(clients[2]))

            let end = ContinuousClock.now + .seconds(1)
            // Whichever comes second has to wait as well.
            let other = Task {
                await test.transport.disconnect()
                return hasEnded(master)
            }
            await test.transport.disconnect()
            #expect(ContinuousClock.now < end)
            #expect(await other.value)
            for process in clients + [master] { #expect(hasEnded(process)) }
            for group in clients + [master] { #expect(await hasEnded(-group, by: end)) }
            #expect(test.runtimeFiles == [])

            await #expect(throws: VFSError.connectionLost) { try await reading.value }
            if let closing { #expect(await closing.value == 255) }
            for channel in [sftp, cat, sleep] { #expect(await channel.close() == 255) }
            await #expect(throws: VFSError.connectionLost) { try await test.transport.openExec("true") }
        }
    }

    @Test(.requires(.sshBastion), arguments: Route.allCases)
    func aTransportThatIsDroppedLeavesNoProcess(route: Route) async throws {
        let test = try SSHTestConnection()
        defer { try? FileManager.default.removeItem(atPath: test.root) }
        let master = try await logInAndDrop(test.settings, route)
        #expect(await isGroupGone(master))
        #expect(try await remainingProcesses(under: test.root) == [])
    }

    private func logInAndDrop(_ settings: SSHTransportSettings, _ route: Route) async throws -> pid_t {
        let transport = SSHProcessTransport(settings: settings, connection: UUID(), peerCheck: .none)
        try await transport.connect(route.spec(), prompts: try password())
        return try #require(await transport.masterPID)
    }
}
