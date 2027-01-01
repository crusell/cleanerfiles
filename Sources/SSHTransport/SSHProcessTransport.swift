import Diagnostics
import Foundation
import Synchronization
import VFS

private let log = Log(.sshTransport)

/// What every connection of one engine has in common.
public struct SSHTransportSettings: Sendable {
    let runtimeDirectory: String
    let knownHosts: KnownHostsStore
    let homeDirectory: String
    let userName: String
    let authSocket: String?
    let askpassPath: String

    /// `runtimeDirectory` is the private directory of security.md section 5.6 and must exist. `knownHosts` is the only
    /// store of its file. `authSocket` is the app's `SSH_AUTH_SOCK`. `askpassPath` is the path of `cfm-askpass`.
    public init(
        runtimeDirectory: String, knownHosts: KnownHostsStore, homeDirectory: String, userName: String,
        authSocket: String?, askpassPath: String
    ) {
        self.runtimeDirectory = runtimeDirectory
        self.knownHosts = knownHosts
        self.homeDirectory = homeDirectory
        self.userName = userName
        self.authSocket = authSocket
        self.askpassPath = askpassPath
    }

    func environment(askpassSocket: String, askpassToken: String) throws(VFSError) -> [String: String] {
        try SSHEnvironment(
            homeDirectory: homeDirectory, userName: userName, authSocket: authSocket, askpassPath: askpassPath,
            askpassSocket: askpassSocket, askpassToken: askpassToken
        ).variables
    }
}

/// One connection through `/usr/bin/ssh`: a ControlMaster that logs in, and a mux client for each channel
/// (protocols.md sections 3.2 and 3.3).
public actor SSHProcessTransport: SSHChannelProvider {
    private enum State {
        case idle
        /// Cancelling the task ends the attempt. It ends only when no process of it is left.
        case connecting(Task<SSHConnection, any Error>)
        /// Also after the master was lost, until the next `connect` or `disconnect`.
        case connected(SSHConnection)
        /// The same as idle once the task has ended.
        case disconnecting(Task<Void, Never>)
    }

    private let settings: SSHTransportSettings
    private let connection: ConnectionID
    private let peerCheck: AskpassPeerCheck
    private let loginTimeLimit: Duration
    private let keepAliveInterval: Duration
    private var state = State.idle
    /// The master of the attempt that runs.
    private var loginMaster: ChildProcess?

    /// Accepts only our team's `cfm-askpass` on macOS; on Linux there is no such check.
    public init(settings: SSHTransportSettings, connection: ConnectionID) {
        #if os(macOS)
            self.init(settings: settings, connection: connection, peerCheck: .sameTeam)
        #else
            self.init(settings: settings, connection: connection, peerCheck: .none)
        #endif
    }

    /// For tests, and for an engine built with CFM_ADHOC_PEERS. `loginTimeLimit` is for connect and authentication
    /// together, because they cannot be told apart from outside. It counts from the start of the master, and not while
    /// a question waits for the user. An attempt that follows a decision about a host key has the full time again.
    package init(
        settings: SSHTransportSettings, connection: ConnectionID, peerCheck: AskpassPeerCheck,
        loginTimeLimit: Duration = .seconds(50), keepAliveInterval: Duration = .seconds(30)
    ) {
        self.settings = settings
        self.connection = connection
        self.peerCheck = peerCheck
        self.loginTimeLimit = loginTimeLimit
        self.keepAliveInterval = keepAliveInterval
    }

    deinit {
        // An attempt keeps the transport, so it cannot be running.
        if case .connected(let connection) = state { connection.terminate() }
    }

    /// Process id and group of the master; nil without one. For tests.
    var masterPID: pid_t? {
        let master = if case .connected(let connection) = state { connection.master } else { loginMaster }
        return master.flatMap { $0.exit == nil ? $0.pid : nil }
    }

    /// Allowed again after `disconnect()`, after a failure and after the master was lost. A call while connected or
    /// connecting throws `unsupported`.
    public func connect(_ spec: ConnectionSpec, prompts: any SSHPromptHandler) async throws {
        // The files of the new attempt have the names of the old ones.
        let previous: Task<Void, Never>?
        switch state {
        case .idle: previous = nil
        case .disconnecting(let ending): previous = ending
        case .connected(let connection) where connection.loss != nil: previous = Task { await connection.end() }
        case .connecting, .connected: throw VFSError.unsupported(operation: "connect")
        }
        let attempt = Task {
            await previous?.value
            return try await logIn(spec, prompts: prompts)
        }
        state = .connecting(attempt)
        let result = await withTaskCancellationHandler {
            await attempt.result
        } onCancel: {
            attempt.cancel()
        }

        // Otherwise `disconnect()` came meanwhile.
        let isCurrent = if case .connecting(attempt) = state { true } else { false }
        switch result {
        case .success(let connection) where isCurrent && !Task.isCancelled:
            state = .connected(connection)
        case .success(let connection):
            let ending = Task { await connection.end() }
            if isCurrent { state = .disconnecting(ending) }
            await ending.value
            throw VFSError.cancelled
        case .failure(let error):
            if isCurrent { state = .idle }
            throw error
        }
    }

    /// Throws only when `ssh` cannot be started or the connection is gone. What the server says to the request comes with
    /// the first `read`.
    public func openSubsystem(_ name: String) async throws -> any SSHChannel {
        let connection = try current()
        return try connection.open(try connection.invocation.subsystem(name))
    }

    /// As `openSubsystem(_:)`.
    public func openExec(_ command: [UInt8]) async throws -> any SSHChannel {
        let connection = try current()
        return try connection.open(try connection.invocation.exec(command))
    }

    /// Starts nothing. Throws while there is no master that the terminal could use.
    public func terminalInvocation() async throws -> [String] { try current().invocation.terminal() }

    /// Returns why the connection was lost, once its master has ended, and `connectionLost` when there is no
    /// connection. It does not end by cancelling the task: `disconnect()` brings it about.
    public func waitForLoss() async -> VFSError {
        // Not `current()`, which throws the reason when the master has ended already.
        guard case .connected(let connection) = state else { return .connectionLost }
        _ = await connection.master.waitForExit()
        return connection.loss ?? .connectionLost
    }

    /// Ends the attempt or the connection with all its channels at once, and returns when no `ssh` of it is left.
    public func disconnect() async {
        let ending: Task<Void, Never>
        switch state {
        case .idle: return
        case .disconnecting(let task): ending = task
        case .connecting(let attempt):
            attempt.cancel()
            ending = Task {
                if case .success(let connection) = await attempt.result { await connection.end() }
            }
        case .connected(let connection):
            ending = Task { await connection.end() }
        }
        state = .disconnecting(ending)
        await ending.value
    }

    private func current() throws(VFSError) -> SSHConnection {
        guard case .connected(let connection) = state else { throw .connectionLost }
        if let loss = connection.loss { throw loss }
        return connection
    }

    // MARK: Login

    private func logIn(
        _ spec: ConnectionSpec, prompts: any SSHPromptHandler
    ) async throws(VFSError) -> SSHConnection {
        let paths = try SSHRuntimePaths(runtimeDirectory: settings.runtimeDirectory, connection: connection)
        let invocation = try SSHInvocation(spec: spec, paths: paths, homeDirectory: settings.homeDirectory)
        guard let options = spec.options.ssh else { throw .nameInvalid(ConnectionField.options.rawValue) }
        let hostKeys = HostKeyFlow(
            connection: connection, store: settings.knownHosts, scratchPath: paths.scratchKnownHostsFile,
            homeDirectory: settings.homeDirectory, handler: prompts)
        // For every `ssh` but the master. None of them asks, and `cfm-askpass` would find no engine there.
        let environment = try settings.environment(askpassSocket: "/dev/null", askpassToken: "")
        let channel: SSHMasterChannel = spec.protocol == .scp ? .cat : .sftp
        var hosts: SSHResolution?
        var agentFailure: VFSError?
        while true {
            let failure: VFSError
            do throws(VFSError) {
                let configFile = try invocation.configFile(
                    knownHostsFile: settings.knownHosts.path,
                    scratchKnownHostsFile: try await hostKeys.prepareAttempt(),
                    keepAliveInterval: keepAliveInterval)
                try configFile.write(to: paths.configFile)
                // Once, because a later attempt differs in the scratch file only.
                let resolved: SSHResolution
                if let hosts {
                    resolved = hosts
                } else {
                    resolved = try await invocation.resolveHosts(
                        channel: channel, environment: environment, homeDirectory: settings.homeDirectory)
                    hosts = resolved
                    await hostKeys.setHops(resolved)
                    agentFailure = await failureOfAgent(of: resolved.target, options)
                    // A newer attempt may already use the files of this one.
                    if Task.isCancelled { throw .cancelled }
                    // The connection names this agent. Another one may be a leftover, and `ssh` can do without it.
                    if let agentFailure, !options.agentSocketPath.isEmpty { throw agentFailure }
                }
                let connection = try await startMaster(
                    invocation, hosts: resolved, paths: paths, channel: channel, environment: environment,
                    authentication: options.authentication, prompts: prompts, hostKeys: hostKeys)
                await hostKeys.finishLogin()
                return connection
            } catch {
                if agentFailure != nil, case .authenticationFailed(let reason) = error {
                    // Still a refused login, which may not be repeated, and perhaps one of a jump host.
                    failure = .authenticationFailed(reason: "\(SSHAgentSocket.unreachable). \(reason)")
                } else {
                    failure = error
                }
            }
            await hostKeys.settle()
            paths.removeFiles()
            // Another attempt, or the end.
            try await hostKeys.prepareRetry(after: failure)
        }
    }

    /// With a key or a password, the agent is not what the user relies on, so it is not tried.
    private func failureOfAgent(of target: SSHResolvedHost, _ options: SSHOptions) async -> VFSError? {
        guard options.authentication == .agent,
            let path = SSHAgentSocket.path(identityAgent: target.identityAgent, authSocket: settings.authSocket)
        else { return nil }
        return await SSHAgentSocket.failure(at: path, within: loginTimeLimit)
    }

    private func startMaster(
        _ invocation: SSHInvocation, hosts: SSHResolution, paths: SSHRuntimePaths, channel: SSHMasterChannel,
        environment: [String: String], authentication: SSHAuthentication, prompts: any SSHPromptHandler,
        hostKeys: HostKeyFlow
    ) async throws(VFSError) -> SSHConnection {
        let router = SSHPromptRouter(
            classifier: PromptClassifier(
                target: hosts.target, jumpHosts: hosts.jumpHosts, authentication: authentication),
            handler: prompts, hostKeys: hostKeys)
        let askpass = try AskpassServer(runtimeDirectory: settings.runtimeDirectory, peerCheck: peerCheck) {
            await router.answer($0)
        }
        defer { askpass.close() }
        let masterEnvironment = try settings.environment(
            askpassSocket: askpass.socketPath, askpassToken: askpass.token)
        let master = try askpass.admitGroup(\.pid) { () throws(VFSError) in
            // Nothing is ever written to the pipe. The master ends when it closes, so also when the engine dies.
            try ChildProcess(
                invocation.controlMaster(channel, behindProxy: hosts.target.isBehindProxy),
                environment: masterEnvironment, input: .pipe, output: .null)
        }
        loginMaster = master
        defer { loginMaster = nil }
        var check: ChildProcess?
        do throws(VFSError) {
            try await waitForLogin(
                master, controlPath: paths.controlPath, router: router, environment: environment, check: &check)
        } catch {
            // First, because the id of the group is free as soon as the master is reaped.
            askpass.close()
            let children = [master, check].compactMap(\.self)
            for child in children { child.terminate() }
            for child in children { _ = await child.waitForExit() }
            if error == .hostKeyRejected, router.hasApprovedEveryHostKey {
                await hostKeys.readChangedKey(in: master.errorOutput)
            }
            throw error
        }
        return SSHConnection(invocation: invocation, paths: paths, master: master, environment: environment)
    }

    /// `ssh` creates the control socket only after the authentication. Throws when the attempt has to end; `check` is then
    /// the `ssh -O check` that may still run.
    private func waitForLogin(
        _ master: ChildProcess, controlPath: String, router: SSHPromptRouter, environment: [String: String],
        check: inout ChildProcess?
    ) async throws(VFSError) {
        var elapsed = Duration.zero
        var last = ContinuousClock.now
        while true {
            if let refusal = router.refusal { throw refusal }
            if let exit = master.exit {
                log.warning("The login failed: ssh ended with status \(.public(String(exit.status)))")
                // A refusal can have come since the look at the start of the loop.
                throw router.refusal
                    ?? SSHFailure.error(standardError: master.errorOutput, status: exit.status, source: .master)
            }
            switch check?.exit?.status {
            case 0: return
            case .some: check = nil  // asked again, as long as the master lives
            case nil where check == nil && FileManager.default.fileExists(atPath: controlPath):
                check = try ChildProcess(
                    SSHInvocation.control("check", controlPath: controlPath), environment: environment, input: .null,
                    output: .null)
            case nil: break
            }
            if elapsed >= loginTimeLimit {
                log.warning("The login timed out")
                throw .timedOut
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { throw .cancelled }
            let now = ContinuousClock.now
            if !router.isWaitingForAnswer { elapsed += now - last }
            last = now
        }
    }
}

/// A master that has logged in, and the mux clients on it. It does not end by itself when it is released: call
/// `terminate()` or `end()`.
final class SSHConnection: Sendable {
    private struct State {
        /// By our own hand, so what `ssh` says then is no failure.
        var isEnding = false
        var hasFiles = true
        /// Those that have not ended, also when nobody holds the channel any more.
        var clients: [pid_t: ChildProcess] = [:]
    }

    let invocation: SSHInvocation
    let master: ChildProcess
    private let paths: SSHRuntimePaths
    private let environment: [String: String]
    /// The length of standard error at the end of the login. What came before, such as the server's banner, is no reason
    /// for a later loss.
    private let loginOutputLength: Int
    private let state = Mutex(State())

    fileprivate init(
        invocation: SSHInvocation, paths: SSHRuntimePaths, master: ChildProcess, environment: [String: String]
    ) {
        self.invocation = invocation
        self.paths = paths
        self.master = master
        self.environment = environment
        loginOutputLength = master.errorOutputLength
        Task { await watch() }
    }

    /// Why the master is gone; nil while it runs.
    var loss: VFSError? {
        guard let exit = master.exit else { return nil }
        if isEnding { return .connectionLost }
        let output = master.errorOutput.suffix(master.errorOutputLength - loginOutputLength)
        return SSHFailure.error(standardError: output, status: exit.status, source: .master)
    }

    /// `terminate()` was called.
    var isEnding: Bool { state.withLock { $0.isEnding } }

    fileprivate func open(_ arguments: [String]) throws(VFSError) -> SSHProcessChannel {
        try open(arguments.map { Array($0.utf8) })
    }

    fileprivate func open(_ arguments: [[UInt8]]) throws(VFSError) -> SSHProcessChannel {
        let client = try ChildProcess(arguments, environment: environment)
        state.withLock { $0.clients[client.pid] = client }
        Task {
            _ = await client.waitForExit()
            state.withLock { state in
                // The id can already belong to a newer client.
                if state.clients[client.pid] === client { state.clients[client.pid] = nil }
            }
        }
        return SSHProcessChannel(client, on: self)
    }

    /// Signals the master and every client. Returns at once.
    fileprivate func terminate() {
        let clients = state.withLock { state in
            state.isEnding = true
            return Array(state.clients.values)
        }
        for child in clients + [master] { child.terminate() }
    }

    /// `terminate()`, and waits until all have ended. More calls wait as well.
    fileprivate func end() async {
        terminate()
        for child in state.withLock({ Array($0.clients.values) }) + [master] { _ = await child.waitForExit() }
        removeFiles()
    }

    /// Clears up after a master that ends by itself.
    private func watch() async {
        let exit = await master.waitForExit()
        removeFiles()
        guard !isEnding else { return }
        log.warning("The connection is lost: the ssh master ended with status \(.public(String(exit.status)))")
        // A client ends when its master is gone.
        try? await Task.sleep(for: .milliseconds(500))
        for client in state.withLock({ Array($0.clients.values) }) { client.terminate() }
    }

    /// Once only, because a later connection uses the same names.
    private func removeFiles() {
        state.withLock { state in
            if state.hasFiles { paths.removeFiles() }
            state.hasFiles = false
        }
    }
}

extension SSHRuntimePaths {
    /// `ssh` removes the control socket itself, unless it was killed. While it creates the socket, the name has a dot and
    /// random letters at the end.
    fileprivate func removeFiles() {
        for path in [controlPath, configFile, scratchKnownHostsFile] { unlink(path) }
        guard let slash = controlPath.lastIndex(of: "/") else { return }
        let folder = controlPath[...slash]
        let unfinished = "\(controlPath[slash...].dropFirst())."
        let files = (try? FileManager.default.contentsOfDirectory(atPath: String(folder))) ?? []
        for file in files where file.hasPrefix(unfinished) { unlink("\(folder)\(file)") }
    }
}
