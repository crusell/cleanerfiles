import Foundation
import Testing

/// The compose stack of `Tests/Servers`, for the faults that toxiproxy cannot make (`testing.md` section 8.1).
///
/// It acts on the project `cfmtest` only, and only while every container of that project was started by this checkout.
/// There is one stack per machine, and it belongs to the working copy that started it.
public struct ComposeStack: Sendable {
    public static let project = "cfmtest"

    /// Takes the arguments of `docker`. The output is standard output, followed by standard error on failure. For
    /// `compose logs` it is both as they were written.
    package typealias Runner = @Sendable (_ arguments: [String]) async throws -> (status: Int32, output: String)

    /// Every verb that can reach `docker compose`.
    private enum Verb: String {
        case ps, pause, unpause, restart, exec, logs
    }

    private struct Refused: Error, CustomStringConvertible {
        let description: String
    }

    /// `Tests/Servers` of this checkout.
    private static let servers = TestEndpoints.current.envFile.deletingLastPathComponent().path

    /// The only service with NET_ADMIN, and its network device.
    private static let netem = (service: "sshd-main", device: "eth0")

    private let run: Runner

    /// Throws when the runtime is not `compose`, or when `CFM_TEST_COMPOSE_PROJECT` is missing or names another project.
    public init(endpoints: TestEndpoints = .current) throws {
        try self.init(endpoints: endpoints) { try await Self.runDocker($0) }
    }

    package init(endpoints: TestEndpoints, run: @escaping Runner) throws {
        guard endpoints.value(for: "CFM_TEST_RUNTIME") == "compose" else {
            throw Refused(description: "CFM_TEST_RUNTIME is not compose")
        }
        guard endpoints.value(for: "CFM_TEST_COMPOSE_PROJECT") == Self.project else {
            throw Refused(description: "CFM_TEST_COMPOSE_PROJECT is not \(Self.project)")
        }
        self.run = run
    }

    /// Docker then calls the service unhealthy until its next health check after the end of the pause, at most 30 s later.
    public func pause(_ service: String) async throws {
        try await compose(.pause, service: service)
    }

    public func unpause(_ service: String) async throws {
        try await compose(.unpause, service: service)
    }

    /// Returns when the container runs again, not when its server answers.
    public func restart(_ service: String) async throws {
        try await compose(.restart, service: service)
    }

    /// Runs `command` as root in the container and returns its output.
    @discardableResult
    public func exec(_ service: String, _ command: [String]) async throws -> String {
        try await compose(.exec, options: ["-T", "-u", "root"], service: service, command: command)
    }

    /// The last `lines` lines of the log of the service's container, its standard output and standard error.
    public func logs(_ service: String, lines: Int = 200) async throws -> String {
        try await compose(.logs, options: ["--no-color", "--no-log-prefix", "--tail", String(lines)], service: service)
    }

    /// Drops every packet that `sshd-main` sends, until `removeFaults`. Throws when the kernel has no `sch_netem`.
    public func dropPackets() async throws {
        try await exec(
            Self.netem.service, ["tc", "qdisc", "add", "dev", Self.netem.device, "root", "netem", "loss", "100%"])
    }

    /// `dropPackets`, or cancels the test if the kernel of the container runtime cannot do it.
    package func dropPacketsOrSkip() async throws {
        do {
            try await dropPackets()
        } catch  where "\(error)".contains("qdisc kind is unknown") || "\(error)".contains("No such file or directory")
        {
            try Test.cancel("the kernel of the container runtime has no sch_netem: \(error)")
        }
    }

    /// Unpauses paused services and removes the rule of `dropPackets`.
    public func removeFaults() async throws {
        // First, because exec fails in a paused container.
        let paused = try await compose(.ps, options: ["--status", "paused", "--services"])
        for service in paused.split(whereSeparator: \.isNewline) {
            try await unpause(String(service))
        }
        let qdiscs = try await exec(Self.netem.service, ["tc", "qdisc", "show", "dev", Self.netem.device])
        if qdiscs.contains("netem") {
            try await exec(Self.netem.service, ["tc", "qdisc", "del", "dev", Self.netem.device, "root"])
        }
    }

    /// Builds every compose command.
    @discardableResult
    private func compose(
        _ verb: Verb, options: [String] = [], service: String? = nil, command: [String] = []
    ) async throws -> String {
        if let service, service.isEmpty || service.hasPrefix("-") {
            throw Refused(description: "not a service name: \"\(service)\"")
        }
        try await checkOwner()
        return try await output(
            of: [
                "compose", "--project-name", Self.project, "--project-directory", Self.servers,
                "--file", Self.servers + "/compose.yaml", "--profile", "*", verb.rawValue,
            ] + options + [service].compactMap(\.self) + command, verb: verb.rawValue, service: service)
    }

    /// As `check_owner` of `scripts/test-servers`, but stricter: a folder that is gone does not pass either.
    private func checkOwner() async throws {
        let output = try await self.output(
            of: [
                "ps", "--all", "--filter", "label=com.docker.compose.project=\(Self.project)",
                "--format", #"{{.Label "com.docker.compose.project.working_dir"}}"#,
            ], verb: "ps", service: nil)
        var folders = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if folders.last == "" { folders.removeLast() }  // the end of the last line
        guard !folders.isEmpty else {
            throw Refused(description: "no stack \(Self.project) is running; start it with scripts/test-servers up")
        }
        func resolved(_ path: String) -> String { URL(filePath: path).resolvingSymlinksInPath().path }
        for folder in folders where !folder.hasPrefix("/") || resolved(folder) != resolved(Self.servers) {
            throw Refused(description: "the stack \(Self.project) belongs to another checkout: \"\(folder)\"")
        }
    }

    private func output(of arguments: [String], verb: String, service: String?) async throws -> String {
        let (status, output) = try await run(arguments)
        guard status == 0 else {
            let name = [verb, service].compactMap(\.self).joined(separator: " ")
            throw Refused(description: "docker \(name) gave status \(status): \(output)")
        }
        return output
    }

    // MARK: - The real runner

    private static func runDocker(_ arguments: [String]) async throws -> (status: Int32, output: String) {
        try await onDedicatedThread {
            // Files and not pipes, so that a plugin of docker that lives on cannot keep the read waiting.
            let base = FileManager.default.temporaryDirectory.appending(path: "compose-\(UUID().uuidString)")
            let files = [base.appendingPathExtension("out"), base.appendingPathExtension("err")]
            defer { for file in files { try? FileManager.default.removeItem(at: file) } }
            for file in files { try Data().write(to: file) }

            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = ["docker"] + arguments
            process.standardInput = FileHandle.nullDevice
            // Both streams of `compose logs` go to one file. sshd logs to its standard error, and `docker compose logs`
            // may pass that on to its own (Compose 2.39 writes it to standard output).
            let merged = arguments.contains(Verb.logs.rawValue)
            let out = try FileHandle(forWritingTo: files[0])
            process.standardOutput = out
            process.standardError = merged ? out : try FileHandle(forWritingTo: files[1])
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            let late = done.wait(timeout: .now() + 30) == .timedOut
            if late {
                process.terminate()
                _ = done.wait(timeout: .now() + 5)
            }
            // A process that still runs has no status.
            let status = late ? -1 : process.terminationStatus
            var output = String(decoding: try Data(contentsOf: files[0]), as: UTF8.self)
            if status != 0, !merged { output += String(decoding: try Data(contentsOf: files[1]), as: UTF8.self) }
            if late { output += "(terminated after 30 s)" }
            return (status, output)
        }
    }
}
