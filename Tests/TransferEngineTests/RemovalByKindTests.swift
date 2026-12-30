import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// In S3 an object `a` and a folder `a/` can exist side by side, so the engine says what kind it removes.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_RemovalByKind: SchedulerFixtures {
    /// The object `a` is hidden beside the folder `a`. With a marker the folder is there until it is removed itself;
    /// without one it went with its last object.
    @Test(arguments: [false, true], [false, true])
    func theFileBesideAFolderStays(isMoved: Bool, isMarked: Bool) async throws {
        let memory = try await memory([TreeNode("from", .directory([TreeNode("a", .directory([small("child")]))]))])
        let to = try await self.memory([TreeNode("to", .directory([]))], id: far)
        let folder = try path("from/a")
        let hasFile = Watched(true)
        var source = RecordingFileSystem(memory)
        source.before = { call in
            guard call.operation == .remove || call.operation == .removeMany, call.paths.contains(folder) else {
                return
            }
            guard call.isDirectory == true else {
                // Such a call removes the object.
                hasFile.update { $0 = false }
                throw VFSError.notFound(folder)
            }
            if !isMarked { try await memory.remove(folder) }
        }
        try await withQueue(sessions: FakeSessions([source, to]), itemPerformer: DataPath()) { test in
            let operation: JobSpec.Operation =
                isMoved
                ? .move(
                    sources: [SourceRef(location: try .at("from/a"))],
                    destinationDirectory: try .at("to", on: far))
                : .delete(targets: [try .at("from/a")])
            let job = try await test.queue.submit(JobSpec(operation: operation))
            #expect(try await test.end(of: job).state == .completed)
        }
        #expect(hasFile.value)
        #expect(try await memory.tree() == ["from": .directory])
        #expect(try await to.tree("to").keys.sorted() == (isMoved ? ["a", "a/child"] : []))
    }

    /// The end of a delete, or a delete of a file, finds the other kind under the name: it is not what was to go.
    @Test(arguments: [JobItem.Kind.file, .directory])
    func whatHasChangedItsKindStays(_ kind: JobItem.Kind) async throws {
        let memory = InMemoryFileSystem()
        try await memory.createDirectory(path("from"))
        if kind == .file {
            try await memory.createDirectory(path("from/entry"))
        } else {
            try await memory.put(Data("somebody's".utf8), at: "from/entry")
        }
        let before = try await memory.tree()
        let delete = try Performing(.delete, kind, from: (memory, "from/entry"))
        let error: VFSError =
            kind == .file ? .isADirectory(try path("from/entry")) : .notADirectory(try path("from/entry"))
        await #expect(throws: error) { try await delete.run(kind == .file ? .start : .finish) }
        #expect(try await memory.tree() == before)
    }
}
