import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// The destination of a promised file, to which the other app holds the access (local-files.md section 5.1).
@Suite(.tags(.unit))
struct Unit_Transfer_HeldDestination {
    private let server = FileSystemID.connection(UUID())

    private func sessions(_ held: Recorder<VFSPath>, failures: Recorder<Bool>) async throws -> FakeSessions {
        let far = try await memory([TreeNode("a", .directory([TreeNode("x", .file(size: 10, seed: 1))]))], id: server)
        var mac = HookedFileSystem(wrapped: try await memory([TreeNode("to", .directory([]))]))
        mac.holdsAccess = { held.append($0) }
        mac.beforeWrite = { _ in
            if failures.values.isEmpty {
                failures.append(true)
                throw VFSError.readOnly
            }
        }
        return FakeSessions([far, mac])
    }

    private func spec(isHeld: Bool?) throws -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at("a", on: server), newName: FileName(raw: Data("b".utf8)))],
                destinationDirectory: try .at("to")),
            destinationIsHeld: isHeld)
    }

    /// Nobody holds it any more once the job has ended.
    @Test(arguments: [false, true])
    func itIsHeldUntilTheJobEndsAndNotForRetry(restarts: Bool) async throws {
        let held = Recorder<VFSPath>()
        let failures = Recorder<Bool>()
        let sessions = try await sessions(held, failures: failures)
        try await withQueues(restarts: restarts, sessions: sessions, itemPerformer: DataPath()) { test in
            let id = try await test.queue.submit(spec(isHeld: true))
            #expect(try await test.end(of: id).state != .completed)
            #expect(Set(held.values) == [try Location.at("to/b").path])
            return id
        } second: { test, id in
            let count = held.values.count
            #expect(try await test.retry(id).state == .completed)
            #expect(held.values.count == count)
            let job = try await test.queue.jobs().first { $0.id == id }
            #expect(try #require(job).spec.destinationIsHeld == nil)
        }
    }

    @Test func withoutTheFieldNothingIsHeld() async throws {
        let held = Recorder<VFSPath>()
        let failures = Recorder<Bool>()
        failures.append(true)
        try await withQueue(
            sessions: try await sessions(held, failures: failures), itemPerformer: DataPath()
        ) { test in
            let id = try await test.queue.submit(spec(isHeld: nil))
            #expect(try await test.end(of: id).state == .completed)
            #expect(held.values.isEmpty)
        }
    }
}
