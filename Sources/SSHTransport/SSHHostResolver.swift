import Diagnostics
import Foundation
import VFS

private let log = Log(.sshTransport)

/// What `ssh -G` says about the target and the jump hosts on the way to it: input for `PromptClassifier`.
struct SSHResolution: Sendable {
    let target: SSHResolvedHost
    /// By the name under which an output lists the host. One that could not be resolved is missing.
    let jumpHosts: [String: SSHResolvedHost]
}

extension SSHInvocation {
    /// Runs `ssh -G` for the target and then for every jump host that an output names, until none is new. The file at
    /// `SSHRuntimePaths.configFile` must exist. A jump host that cannot be resolved is left out, so that no prompt
    /// counts as the target's password (security.md section 5.7). `timeout` limits each run, because a `Match exec` in
    /// the user's config can hang.
    func resolveHosts(
        channel: SSHMasterChannel, environment: [String: String], homeDirectory: String,
        timeout: Duration = .seconds(20)
    ) async throws(VFSError) -> SSHResolution {
        func host(_ arguments: [String]) async throws(VFSError) -> SSHResolvedHost {
            let output = try await sshOutput(arguments, environment: environment, timeout: timeout)
            guard let host = SSHResolvedHost(output: output, homeDirectory: homeDirectory) else {
                throw .protocolViolation(detail: "ssh -G named no user or host")
            }
            return host
        }

        let target = try await host(resolve(channel))
        var jumpHosts: [String: SSHResolvedHost] = [:]
        var named = target.jumpHosts
        var seen: Set<String> = []
        while let name = named.popLast() {
            guard seen.insert(name).inserted else { continue }
            do throws(VFSError) {
                let jump = try await host(resolve(jumpHost: name))
                jumpHosts[name] = jump
                named += jump.jumpHosts
            } catch {
                if error == .cancelled { throw error }
                log.warning("Could not resolve a jump host, so no stored password is used")
            }
        }
        return SSHResolution(target: target, jumpHosts: jumpHosts)
    }
}

/// The whole standard output of an `ssh` that ends by itself with status 0.
private func sshOutput(
    _ arguments: [String], environment: [String: String], timeout: Duration
) async throws(VFSError) -> String {
    let child = try ChildProcess(arguments, environment: environment, input: .null)
    let timer = Task {
        try await Task.sleep(for: timeout)
        child.terminate()
    }
    defer { timer.cancel() }

    var output = Data()
    var isComplete = false
    do throws(VFSError) {
        while let chunk = try await child.read(upTo: 64 << 10) { output += chunk }
        isComplete = true
    } catch {
        child.terminate()
    }
    let exit = await child.waitForExit()
    if Task.isCancelled { throw .cancelled }
    if isComplete, exit.status == 0 { return String(decoding: output, as: UTF8.self) }

    timer.cancel()
    // The timer's task succeeds only when the time was up.
    if case .success = await timer.result { throw .timedOut }
    throw SSHFailure.error(standardError: child.errorOutput, status: exit.status, source: .master)
}
