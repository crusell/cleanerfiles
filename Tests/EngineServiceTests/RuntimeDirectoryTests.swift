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

    @Test func aStaleDirectoryOfADeadProcessIsRemoved() throws {
        try withParent { parent in
            let outside = parent + "/outside"
            try makeDirectory(outside)
            let stale = "\(parent)/cfm-\(try deadProcess())-abc123"
            try makeDirectory(stale)
            try files.createSymbolicLink(atPath: stale + "/link", withDestinationPath: outside)

            _ = try RuntimeDirectory(parent: parent)
            #expect(!files.fileExists(atPath: stale))
            #expect(files.fileExists(atPath: outside + "/file"))
        }
    }

    @Test func everythingElseStays() throws {
        try withParent { parent in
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

            _ = try RuntimeDirectory(parent: parent)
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
        let parent = files.temporaryDirectory.appending(path: "runtime-\(UUID().uuidString)").path
        try files.createDirectory(atPath: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(atPath: parent) }
        try body(parent)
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
