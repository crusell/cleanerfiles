import Foundation
import TestSupport

let packageRoot = URL(filePath: #filePath)  // <root>/Tests/TestSupportTests/ScriptRun.swift
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Runs `script` with the programs in `stubs` before those of `PATH`, and with `changes` to the environment, where nil
/// removes a variable. The output is standard output and standard error together.
func runScript(
    _ script: URL, _ arguments: [String], stubs: URL, environment changes: [String: String?]
) async throws -> (status: Int32, output: String) {
    try await onDedicatedThread {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = script
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = stubs.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        for (name, value) in changes { environment[name] = value }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }
}
