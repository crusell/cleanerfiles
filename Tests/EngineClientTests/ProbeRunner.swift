import Foundation
import TestSupport

/// One run of the bundle's `EngineProbe` (docs/testing.md section 12).
struct ProbeRun: Sendable {
    /// One JSON object of the probe's output. Which values are there depends on `kind`.
    struct Line: Decodable, Equatable {
        var kind: String
        var processID: pid_t?
        var time: Double?
        var name: String?
        var entries: Int?
        var first: String?
        var batchCount: Int?
        var message: String?
        var milliseconds: Double?
        var counter: Int?
        var counterLater: Int?
        var job: UUID?
        var state: String?
        var pauseReason: String?
        var itemsDone: Int?
        var itemsTotal: Int?
        var bytesDone: UInt64?
        var bytesTotal: UInt64?
        var sources: Int?
        var bytes: UInt64?
        var items: Int?
        var hasEndedInOrder: Bool?
        var copy: Int?
        var update: Int?
        var delete: Int?
        var conflict: Int?
        var identical: Int?
        var errors: Int?
        var hasMore: Bool?
        var domain: String?
        var code: Int?
    }

    struct DeadlineExceeded: Error {
        let lines: [Line]
    }

    struct EngineIsLeft: Error {
        let processID: pid_t
    }

    let processID: pid_t
    /// 133 means a trap, as when an active session is released or cancelled wrongly (ADR 0001).
    let status: Int32
    let lines: [Line]
    /// Not before the probe has quit.
    let quit: Date

    func lines(_ kind: String) -> [Line] { lines.filter { $0.kind == kind } }

    /// launchd ends the engine of a process that has quit. Throws if one that the probe has reported lives on for 15 s.
    func waitUntilEnginesAreGone() async throws {
        for engine in Set(lines.compactMap(\.processID)) {
            let end = ContinuousClock.now + .seconds(15)
            while kill(engine, 0) == 0 {
                guard .now < end else { throw EngineIsLeft(processID: engine) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Runs the probe until it has quit. After `deadline` it throws. `onEngine` gets the process id of the first hello
    /// line at once.
    ///
    /// Works on a thread of its own, because the other tests can keep all threads of the concurrency pool busy.
    static func run(
        _ arguments: [String], in bundle: URL, deadline: Duration = .seconds(60),
        onEngine: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) async throws -> ProbeRun {
        try await onDedicatedThread { try runBlocking(arguments, bundle, .now + deadline, onEngine: onEngine) }
    }

    private static func runBlocking(
        _ arguments: [String], _ bundle: URL, _ deadline: ContinuousClock.Instant, onEngine: (pid_t) -> Void
    ) throws -> ProbeRun {
        var lines: [Line] = []
        do {
            let (processID, status) = try ProbeProcess.run(arguments, in: bundle, until: deadline) { data in
                let line = try JSONDecoder().decode(Line.self, from: data)
                if let engine = line.processID, !lines.contains(where: { $0.processID != nil }) { onEngine(engine) }
                lines.append(line)
            }
            return ProbeRun(processID: processID, status: status, lines: lines, quit: Date())
        } catch is ProbeProcess.DeadlineExceeded {
            throw DeadlineExceeded(lines: lines)
        }
    }
}

enum ProbeProcess {
    struct DeadlineExceeded: Error {}

    /// Starts the probe, with its support and cache paths in a temporary folder, and gives each line of its output to
    /// `onLine`. Blocks its thread until the probe has quit. The probe never outlives the call, also when it throws.
    /// `preparing` gets the support path before the probe starts; if it throws, no probe starts.
    static func run(
        _ arguments: [String], in bundle: URL, executable: String = "EngineProbe",
        until deadline: ContinuousClock.Instant, input: Pipe? = nil,
        preparing: (URL) throws -> Void = { _ in }, onLine: (Data) throws -> Void
    ) throws -> (processID: pid_t, status: Int32) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let support = folder.appending(path: "support")
        try preparing(support)

        let process = Process()
        let pipe = Pipe()
        process.executableURL = bundle.appending(path: "Contents/MacOS/\(executable)")
        process.arguments =
            arguments + [
                "--support", support.path, "--cache", folder.appending(path: "cache").path,
            ]
        // The probe passes `SSH_AUTH_SOCK` on in its hello, and no test may reach the user's agent.
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_AUTH_SOCK"] = nil
        process.environment = environment
        if let input { process.standardInput = input }
        process.standardOutput = pipe
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        let output = pipe.fileHandleForReading
        var rest = Data()
        while true {
            let milliseconds = (deadline - .now) / .milliseconds(1)
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard milliseconds > 0 else { throw DeadlineExceeded() }
            // No result: the time is up, or a signal interrupted the call.
            guard poll(&descriptor, 1, Int32(milliseconds)) > 0 else { continue }
            let data = output.availableData
            if data.isEmpty { break }
            rest += data
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(rest[..<end])
                rest = Data(rest[(end + 1)...])
                try onLine(line)
            }
        }
        process.waitUntilExit()
        return (process.processIdentifier, process.terminationStatus)
    }
}
