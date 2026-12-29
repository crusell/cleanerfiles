import Foundation
import Testing

/// What `scripts/test-servers` does before it touches a server. The rest needs Docker and is checked by the L3 tests.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_TestServersScript {
    private func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/test-servers")
        process.arguments = arguments
        // No Docker answers here, so no test can reach a real one.
        process.environment = ProcessInfo.processInfo.environment
            .merging(["DOCKER_HOST": "unix:///nonexistent/docker.sock"]) { $1 }
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    @Test(arguments: [[], ["bogus"], ["up", "bogus"], ["status", "now"]])
    func wrongArgumentsPrintTheUsage(arguments: [String]) throws {
        let result = try run(arguments)
        #expect(result.status == 2)
        #expect(result.output.contains("usage:"), "\(result.output)")
    }

    @Test(arguments: ["up", "status", "reset", "down"])
    func withoutDockerItSaysSo(command: String) throws {
        let result = try run([command])
        #expect(result.status == 1)
        #expect(result.output.contains("Docker is not available"), "\(result.output)")
    }
}
