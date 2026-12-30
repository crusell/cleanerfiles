import Foundation
import VFS

public struct RunningProcess: Equatable, Sendable {
    public let pid: pid_t
    public let group: pid_t
    public let arguments: String
}

/// Those with `root` in their arguments.
public func runningProcesses(under root: String) async throws -> [RunningProcess] {
    let list = try await onDedicatedThread {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,pgid=,args="]
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = output
        try process.run()
        let list = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw VFSError.other(domain: "ps", code: Int(process.terminationStatus), message: "ps failed")
        }
        return list
    }
    return String(decoding: list, as: UTF8.self).split(separator: "\n").compactMap { line in
        let fields = line.split(separator: " ", maxSplits: 2)
        guard fields.count == 3, fields[2].contains(root), let pid = pid_t(fields[0]), let group = pid_t(fields[1])
        else { return nil }
        return RunningProcess(pid: pid, group: group, arguments: String(fields[2]))
    }
}
