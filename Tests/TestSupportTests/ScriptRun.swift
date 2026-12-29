import Foundation
import TestSupport

let packageRoot = URL(filePath: #filePath)  // <root>/Tests/TestSupportTests/ScriptRun.swift
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Runs `script` with bash, after `standIns`, a file with a bash function for each program to replace, and with `changes`
/// to the environment, where nil removes a variable. The output is standard output and standard error together.
///
/// bash reads both files. To execute a file that this process has just written can fail on Linux with "Text file busy":
/// a child that another test starts meanwhile holds the descriptor of the write until it executes its own program.
func runScript(
    _ script: URL, _ arguments: [String], standIns: URL, environment changes: [String: String?]
) async throws -> (status: Int32, output: String) {
    try await onDedicatedThread {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [script.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["BASH_ENV"] = standIns.path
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
