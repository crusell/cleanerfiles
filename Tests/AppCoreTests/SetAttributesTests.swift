import Darwin
import EngineProtocol
import Foundation
import LocalFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import AppCore

/// The queue of the engine, without the process, on the files of a folder of its own.
@Suite(.tags(.localDisk, .local), .timeLimit(.minutes(1)))
struct LocalDisk_Transfer_SetAttributes {
    private func withFile(_ body: (VFSPath, TransferQueue) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "set-attributes-\(UUID().uuidString)")
        let journal = folder.appending(path: "journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let file = folder.appending(path: "file")
        try Data("content".utf8).write(to: file)
        defer {
            _ = chflags(file.path, 0)
            try? FileManager.default.removeItem(at: folder)
        }
        #expect(chmod(file.path, 0o644) == 0)
        let queue = try await TransferQueue.open(
            directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: Disk(),
            settings: EngineSettings(), clock: .system, performer: DataPath(), onJobChange: { _ in })
        try await body(DiskFileSystem.path(file.path), queue)
    }

    /// Runs one job to its end.
    private func change(_ path: VFSPath, _ changes: AttributeChanges, _ queue: TransferQueue) async throws -> Job {
        let id = try await queue.submit(
            JobSpec(operation: .setAttributes(targets: [Location(fileSystem: .local, path: path)], changes: changes)))
        for _ in 0..<5000 {
            if let job = try await queue.jobs().first(where: { $0.id == id }), job.state.isTerminal { return job }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw NotMet()
    }

    private func expectDone(_ job: Job, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(job.state == .completed, sourceLocation: sourceLocation)
    }

    private func status(_ path: VFSPath) -> stat {
        var status = stat()
        #expect(lstat(DiskFileSystem.filePath(path), &status) == 0)
        return status
    }

    private func tags(_ path: VFSPath) throws -> [String] {
        let url = URL(filePath: DiskFileSystem.filePath(path))
        return try url.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
    }

    @Test func modeLockAndTagsChangeOnDisk() async throws {
        try await withFile { file, queue in
            try await expectDone(change(file, AttributeChanges(permissions: 0o640), queue))
            #expect(status(file).st_mode & 0o7777 == 0o640)

            try await expectDone(change(file, AttributeChanges(tags: ["cfm one", "cfm two"]), queue))
            let tags = try tags(file)
            #expect(Set(tags) == ["cfm one", "cfm two"])

            try await expectDone(change(file, AttributeChanges(locked: true), queue))
            #expect(status(file).st_flags & UInt32(UF_IMMUTABLE) != 0)
            #expect(status(file).st_mode & 0o7777 == 0o640)

            try await expectDone(change(file, AttributeChanges(locked: false), queue))
            #expect(status(file).st_flags & UInt32(UF_IMMUTABLE) == 0)
        }
    }

    @Test func theOwnerCannotBeChanged() async throws {
        try await withFile { file, queue in
            let before = status(file)
            let job = try await change(file, AttributeChanges(owner: "root"), queue)
            #expect(job.state == .failed)
            #expect(job.summary?.frequentErrors.first?.error == .unsupported(operation: "owner"))
            #expect(status(file).st_uid == before.st_uid && status(file).st_mode == before.st_mode)
        }
    }
}
