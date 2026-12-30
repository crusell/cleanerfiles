import Foundation
import VFS

public struct RunningProcess: Equatable, Sendable {
    public let pid: pid_t
    package let parent: pid_t
    public let group: pid_t
    public let arguments: String
}

/// Those with `root` in their arguments.
public func runningProcesses(under root: String) async throws -> [RunningProcess] {
    try await onDedicatedThread { try processTable() }.filter { $0.arguments.contains(root) }
}

/// Every process of this machine. Blocks the thread.
package func processTable() throws -> [RunningProcess] {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(filePath: "/bin/ps")
    process.arguments = ["-axww", "-o", "pid=,ppid=,pgid=,args="]
    process.environment = ["LC_ALL": "C"]
    process.standardOutput = output
    let ended = try startAndWatch(process)
    let list = output.fileHandleForReading.readDataToEndOfFile()
    ended.wait()
    guard process.terminationStatus == 0 else {
        throw VFSError.other(domain: "ps", code: Int(process.terminationStatus), message: "ps failed")
    }
    return String(decoding: list, as: UTF8.self).split(separator: "\n").compactMap { line in
        let fields = line.split(separator: " ", maxSplits: 3)
        guard fields.count == 4, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]), let group = pid_t(fields[2])
        else { return nil }
        // `sshd` pads a title that it has set with spaces.
        return RunningProcess(
            pid: pid, parent: parent, group: group, arguments: fields[3].trimmingCharacters(in: .whitespaces))
    }
}

/// Starts `process` and returns what is signalled when it has ended. `waitUntilExit` turns a run loop, and on a
/// thread without a running one it has been seen never to return.
package func startAndWatch(_ process: Process) throws -> DispatchSemaphore {
    let ended = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in ended.signal() }
    try process.run()
    return ended
}
