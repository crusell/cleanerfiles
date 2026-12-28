import Foundation
import TestSupport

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

func askpassEnvironment(_ server: AskpassServer) -> [String: String] {
    ["CFM_ASKPASS_SOCKET": server.socketPath, "CFM_ASKPASS_TOKEN": server.token]
}

func askpass(_ prompt: String, _ server: AskpassServer, program: URL = askpassTool) async throws -> ToolRun {
    try await tool([prompt], askpassEnvironment(server), program: program)
}
