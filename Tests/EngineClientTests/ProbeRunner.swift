import Foundation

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
    }

    struct DeadlineExceeded: Error {
        let lines: [Line]
    }

    let processID: pid_t
    /// 133 means a trap, as when an active session is released or cancelled wrongly (ADR 0001).
    let status: Int32
    let lines: [Line]
    /// Not before the probe has quit.
    let quit: Date

    func lines(_ kind: String) -> [Line] { lines.filter { $0.kind == kind } }

    /// Starts the probe, with its support and cache paths in a temporary folder, and waits until it has quit. After
    /// `deadline` it throws. The probe never outlives the call. `onEngine` gets the process id of the first hello line at once.
    ///
    /// Works on a thread of its own, because the other tests can keep all threads of the concurrency pool busy.
    static func run(
        _ arguments: [String], in bundle: URL, deadline: Duration = .seconds(60),
        onEngine: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) async throws -> ProbeRun {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(
                    with: Result { try runBlocking(arguments, bundle, .now + deadline, onEngine: onEngine) })
            }
        }
    }

    private static func runBlocking(
        _ arguments: [String], _ bundle: URL, _ deadline: ContinuousClock.Instant, onEngine: (pid_t) -> Void
    ) throws -> ProbeRun {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = bundle.appending(path: "Contents/MacOS/EngineProbe")
        process.arguments =
            arguments + [
                "--support", folder.appending(path: "support").path, "--cache", folder.appending(path: "cache").path,
            ]
        process.standardOutput = pipe
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }

        let output = pipe.fileHandleForReading
        var lines: [Line] = []
        var rest = Data()
        while true {
            let milliseconds = (deadline - .now) / .milliseconds(1)
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard milliseconds > 0 else { throw DeadlineExceeded(lines: lines) }
            // No result: the time is up, or a signal interrupted the call.
            guard poll(&descriptor, 1, Int32(milliseconds)) > 0 else { continue }
            let data = output.availableData
            if data.isEmpty { break }
            rest += data
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                let line = try JSONDecoder().decode(Line.self, from: rest[..<end])
                rest = Data(rest[(end + 1)...])
                if let engine = line.processID, !lines.contains(where: { $0.processID != nil }) { onEngine(engine) }
                lines.append(line)
            }
        }
        process.waitUntilExit()
        return ProbeRun(
            processID: process.processIdentifier, status: process.terminationStatus, lines: lines, quit: Date())
    }
}
