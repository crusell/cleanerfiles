import Foundation
import TestSupport
import Testing

@testable import EngineService

@Suite(.tags(.unit))
struct Unit_Engine_RuntimeDirectory {
    private let files = FileManager.default

    @Test func itIsPrivateAndNamedAfterTheProcess() throws {
        try withParent { parent in
            let directory = try RuntimeDirectory(parent: parent)

            var status = stat()
            #expect(lstat(directory.path, &status) == 0)
            #expect(status.st_mode == S_IFDIR | 0o700)
            #expect(status.st_uid == geteuid())
            #expect(directory.path.hasPrefix("\(parent)/cfm-\(getpid())-"))
            #expect(try RuntimeDirectory(parent: parent).path != directory.path)
        }
    }

    @Test func theDefaultParentIsTheTemporaryDirectoryOfTheUser() {
        #expect(RuntimeDirectory.userTemporaryDirectory.hasPrefix("/var/folders/"))
    }

    @Test func removeDeletesItWithItsContent() throws {
        try withParent { parent in
            let directory = try RuntimeDirectory(parent: parent)
            try files.createDirectory(atPath: directory.path + "/sub", withIntermediateDirectories: false)
            try Data("x".utf8).write(to: URL(filePath: directory.path + "/sub/file"))

            directory.remove()
            #expect(try files.contentsOfDirectory(atPath: parent).isEmpty)
        }
    }

    @Test func aStaleDirectoryOfADeadProcessIsRemoved() async throws {
        try await withParent { parent in
            let outside = parent + "/outside"
            try makeDirectory(outside)
            let dead = try deadProcess()
            let stale = ["\(parent)/cfm-\(dead)-abc123", "\(parent)/cfm-\(dead)-def456"]
            try makeDirectory(stale[0])
            try files.createSymbolicLink(atPath: stale[0] + "/link", withDestinationPath: outside)

            // Making a directory removes nothing, because ending the masters in it can take seconds.
            _ = try RuntimeDirectory(parent: parent)
            #expect(files.fileExists(atPath: stale[0]))

            await RuntimeDirectory.removeStale(in: parent).value
            #expect(!files.fileExists(atPath: stale[0]))
            #expect(files.fileExists(atPath: outside + "/file"))

            try makeDirectory(stale[1])
            await RuntimeDirectory.removeStale(in: parent + "/").value
            #expect(!files.fileExists(atPath: stale[1]))
        }
    }

    /// launchd can kill an engine right after its start, so what costs no time is not left to the task.
    @Test func anEmptyStaleDirectoryIsGoneAtOnce() throws {
        try withParent { parent in
            let stale = "\(parent)/cfm-\(try deadProcess())-abc123"
            try files.createDirectory(atPath: stale, withIntermediateDirectories: false)
            _ = RuntimeDirectory.removeStale(in: parent)
            #expect(!files.fileExists(atPath: stale))
        }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")), .timeLimit(.minutes(1)))
    func aStaleDirectoryWithADeadControlSocketIsRemoved() async throws {
        // Short, because the path of a Unix socket has at most 104 bytes.
        try await withParent("/tmp/cfm-\(UUID().uuidString.prefix(8))") { parent in
            let stale = "\(parent)/cfm-\(try deadProcess())-abc123"
            try makeDirectory(stale)
            try deadSocket(stale + "/cdead")

            await RuntimeDirectory.removeStale(in: parent).value
            #expect(!files.fileExists(atPath: stale))
            #expect(try !processArguments().contains(parent))
        }
    }

    @Test func everythingElseStays() async throws {
        try await withParent { parent in
            let dead = try deadProcess()
            // Process 1 belongs to root, so asking about it fails, but not with ESRCH.
            let names = [
                "cfm-\(getpid())-abc123", "cfm-1-abc123", "cfm-0-abc123", "cfm--1-abc123", "cfm-\(dead)",
                "cfm-\(dead)-abc", "cfm-\(dead)-abc123.old", "other-\(dead)-abc123",
            ]
            for name in names { try makeDirectory("\(parent)/\(name)") }
            let file = "\(parent)/cfm-\(dead)-file00"
            try Data().write(to: URL(filePath: file))
            let link = "\(parent)/cfm-\(dead)-link00"
            try files.createSymbolicLink(atPath: link, withDestinationPath: "\(parent)/\(names[0])")

            await RuntimeDirectory.removeStale(in: parent).value
            for name in names { #expect(files.fileExists(atPath: "\(parent)/\(name)/file"), "\(name)") }
            #expect(files.fileExists(atPath: file))
            #expect(files.fileExists(atPath: link))
        }
    }

    @Test func aMissingParentIsAnError() {
        #expect(throws: POSIXError(.ENOENT)) { try RuntimeDirectory(parent: "/nonexistent-\(UUID().uuidString)") }
    }

    // MARK: helpers

    private func withParent(_ body: (String) throws -> Void) throws {
        let parent = temporaryParent()
        try files.createDirectory(atPath: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(atPath: parent) }
        try body(parent)
    }

    private func withParent(_ path: String? = nil, _ body: (String) async throws -> Void) async throws {
        let parent = path ?? temporaryParent()
        try files.createDirectory(atPath: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(atPath: parent) }
        try await body(parent)
    }

    private func temporaryParent() -> String {
        files.temporaryDirectory.appending(path: "runtime-\(UUID().uuidString)").path
    }

    /// A socket that nobody listens on any more.
    private func deadSocket(_ path: String) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        try #require(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
    }

    /// The arguments of every process.
    private func processArguments() throws -> String {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(filePath: "/bin/ps")
        process.arguments = ["-axww", "-o", "args="]
        process.standardOutput = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }

    private func makeDirectory(_ path: String) throws {
        try files.createDirectory(atPath: path, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(filePath: path + "/file"))
    }

    /// The identifier of a process that has just ended.
    private func deadProcess() throws -> Int32 {
        let process = try Process.run(URL(filePath: "/usr/bin/true"), arguments: [])
        process.waitUntilExit()
        return process.processIdentifier
    }
}
