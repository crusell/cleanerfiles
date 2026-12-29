import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private typealias Tree = [String: Node]

private let content = SeededContent(seed: 1).bytes(at: 0, count: 600_000)
private let old = Data("what was there before".utf8)

/// A call that takes effect and then reports that the connection was lost, and what is then expected.
private enum Lost: CaseIterable, Sendable {
    case rename, move, publishing, makeDirectory, keepBothFolder

    var call: (operation: FaultyFileSystem.Operation, path: String) {
        switch self {
        case .rename: (.rename, "from/renamed")
        case .move: (.rename, "to/file")
        case .publishing: (.rename, "to/file")
        case .makeDirectory: (.createDirectory, "to/made")
        case .keepBothFolder: (.createDirectory, "to/folder 2")
        }
    }

    func spec(_ far: FileSystemID) throws -> JobSpec {
        let to = try Location.at("to", on: far)
        switch self {
        case .rename:
            let pair = RenamePair(from: FileName(raw: Data("file".utf8)), to: FileName(raw: Data("renamed".utf8)))
            return JobSpec(operation: .renameBatch(directory: try .at("from", on: far), renames: [pair]))
        case .move:
            let source = SourceRef(location: try .at("from/file", on: far))
            return JobSpec(operation: .move(sources: [source], destinationDirectory: to))
        case .publishing:
            let source = SourceRef(location: try .at("from/file"))
            return JobSpec(operation: .copy(sources: [source], destinationDirectory: to))
        case .makeDirectory:
            return JobSpec(operation: .makeDirectory(at: try .at("to/made", on: far)))
        case .keepBothFolder:
            let source = SourceRef(location: try .at("from/folder"))
            return JobSpec(
                operation: .copy(sources: [source], destinationDirectory: to), conflictPolicy: .keepBoth)
        }
    }

    /// Changes the tree that both ends begin with to what the server has at the end.
    func apply(to tree: inout Tree) {
        switch self {
        case .rename:
            tree["from/file"] = nil
            tree["from/renamed"] = .file(content)
        case .move:
            tree["from/file"] = nil
            tree["to/file"] = .file(content)
        case .publishing: tree["to/file"] = .file(content)
        case .makeDirectory: tree["to/made"] = .directory
        case .keepBothFolder:
            tree["to/folder 2"] = .directory
            tree["to/folder 2/child"] = .file(content)
        }
    }
}

/// The real queue and the real performer: an item whose last answer was lost is repeated, and ends as if it had come.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RepeatedRunQueue: SchedulerFixtures {
    private static let begin: Tree = [
        "from": .directory, "from/file": .file(content), "from/folder": .directory,
        "from/folder/child": .file(content), "to": .directory, "to/folder": .directory,
        "to/folder/kept": .file(old),
    ]

    @Test(arguments: Lost.allCases, [true, false])
    private func aCallWhoseAnswerWasLostIsNotDoneTwice(_ lost: Lost, staysConnected: Bool) async throws {
        let (near, server) = (InMemoryFileSystem(), InMemoryFileSystem(id: far))
        try await near.make(Self.begin)
        try await server.make(Self.begin)
        let sessions = Watched<FakeSessions?>(nil)
        let (once, target) = (Once(), try path(lost.call.path))
        let hooked = HookedFileSystem(
            wrapped: server,
            after: { [far] operation, path in
                guard operation == lost.call.operation, path == target, once.first() else { return }
                if !staysConnected { sessions.value?.setStatus(of: far, isConnected: false) }
                throw VFSError.connectionLost
            })
        try await withDataPath(near, hooked) { test in
            sessions.update { $0 = test.sessions }
            let job = try await test.queue.submit(lost.spec(far))
            let waiting: JobItem.State = staysConnected ? .retryWait : .waitingForConnection
            let items = try await test.items(of: job) { $0.contains { $0.item.state == waiting } }
            let item = try #require(items.first { $0.item.state == waiting })
            #expect(item.item.lastError == .connectionLost && item.attempts == 1)

            await test.time.waitForSleeper()
            test.time.advance(by: .milliseconds(400))
            if !staysConnected { await test.setConnected(true, far) }
            #expect(try await test.queue.items(of: job).allSatisfy { $0.item.state != .done })
            // The rest of the back-off.
            await test.time.waitForSleeper()
            test.time.advance(by: .milliseconds(600))

            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(ended.items.count == (lost == .keepBothFolder ? 2 : 1))
            #expect(ended.items.allSatisfy { $0.item.state == .done && $0.item.lastError == nil })
            #expect(ended.items.allSatisfy { $0.tempName == nil && $0.item.warnings == [] })
            #expect(ended.job.counters.bytesDone == ended.job.counters.bytesTotal)
            #expect(test.conflicts.value.isEmpty)
        }
        var expected = Self.begin
        lost.apply(to: &expected)
        #expect(try await server.tree() == expected)
        #expect(try await near.tree() == Self.begin)
    }

    @Test(arguments: [VFSError.insufficientSpace, .quotaExceeded], [false, true])
    func afterAFullDiskTheCopyIsCompleteAndNothingElseIsLeft(error: VFSError, replaces: Bool) async throws {
        let (near, server) = (InMemoryFileSystem(), InMemoryFileSystem(id: far))
        try await near.make(Self.begin)
        try await server.make(Self.begin)
        if replaces { try await server.put(old, at: "to/file") }
        let before = try await server.tree()
        let isFull = Watched(true)
        // The third chunk finds no room.
        let hooked = HookedFileSystem(
            wrapped: server, beforeWrite: { if isFull.value, $0 >= 2 * ItemCopy.chunkSize { throw error } })
        try await withDataPath(near, hooked) { test in
            var spec = try Lost.publishing.spec(far)
            spec.conflictPolicy = .overwrite
            let job = try await test.queue.submit(spec)
            await test.changes.wait { $0.contains { $0.id == job && $0.state == .paused } }
            let paused = try #require(test.changes.value.last)
            #expect(paused.pauseReason == .destinationFull)
            #expect(paused.counters.itemsFailed == 1 && paused.counters.bytesDone == 0)
            let item = try #require(await test.queue.items(of: job).first)
            #expect(item.item.lastError == error && item.tempName == nil)
            #expect(try await server.tree() == before)

            isFull.update { $0 = false }
            try await test.queue.resume(job)
            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(ended.job.counters.bytesDone == UInt64(content.count))
        }
        var expected = before
        expected["to/file"] = .file(content)
        #expect(try await server.tree() == expected)
        #expect(try await near.tree() == Self.begin)
    }
}
