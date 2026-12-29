import Foundation
import TestSupport
import VFS

@testable import SSHTransport

/// A folder with a short path, because the limit for a socket is 104 bytes.
final class Folder {
    let path: String

    init() throws {
        path = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

struct ToolRun: Equatable {
    static let refused = ToolRun(status: 1, output: Data())

    var status: Int32
    var output: Data
}

/// Next to the test bundle in the build folder.
let askpassTool: URL = {
    #if os(macOS)
        let products = Bundle(for: Folder.self).bundleURL.deletingLastPathComponent()
    #else
        let products = URL(filePath: CommandLine.arguments[0]).deletingLastPathComponent()
    #endif
    return products.appending(path: "cfm-askpass")
}()

/// Runs a program that no `AskpassServer` has admitted.
func tool(
    _ arguments: [String], _ environment: [String: String], program: URL = askpassTool
) async throws -> ToolRun {
    try await onDedicatedThread {
        let process = Process()
        let output = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ToolRun(status: process.terminationStatus, output: data)
    }
}

/// Runs a program as the `ssh` of the attempt that `server` belongs to. Its group replaces the one admitted before, so a
/// server can have only one such run at a time.
func tool(
    _ arguments: [String], _ environment: [String: String], askedOf server: AskpassServer, program: URL = askpassTool
) async throws -> ToolRun {
    var started: ChildProcess?
    try server.admitGroup(\.self) { () throws(VFSError) in
        let child = try ChildProcess([program.path] + arguments, environment: environment, input: .null)
        started = child
        return child.pid
    }
    let child = started!
    var output = Data()
    while let more = try await child.read(upTo: 64 << 10) { output += more }
    return ToolRun(status: await child.waitForExit().status, output: output)
}

func askpassEnvironment(_ server: AskpassServer) -> [String: String] {
    ["CFM_ASKPASS_SOCKET": server.socketPath, "CFM_ASKPASS_TOKEN": server.token]
}

func askpass(_ prompt: String, _ server: AskpassServer, program: URL = askpassTool) async throws -> ToolRun {
    try await tool([prompt], askpassEnvironment(server), askedOf: server, program: program)
}
