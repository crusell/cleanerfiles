import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A disk of file numbers for one local folder. The look at the disk counts an item as there only with the number that the
/// step has for its path.
@MainActor private final class Bench: UndoBench {
    /// Which file is under which path.
    private var disk: [VFSPath: ino_t] = [:]

    /// The folder has one file under each of these names.
    init(_ names: [String]) throws {
        try super.init()
        for (index, file) in names.enumerated() { disk[try path(file)] = ino_t(index + 1) }
        undo.readNumbers = { [weak self] paths in
            await MainActor.run {
                var numbers: [VFSPath: FileNumber] = [:]
                for path in paths { numbers[path] = self?.disk[path].map { FileNumber(device: 1, inode: $0) } }
                return numbers
            }
        }
        undo.look = { [weak self] needs in
            await MainActor.run {
                let missing = Set(
                    needs.items.filter { $0.number == nil || self?.disk[$0.path] != $0.number?.inode }.map(\.path))
                return UndoFinding(
                    missing: missing, gone: missing,
                    obstacle: missing.count == needs.items.count ? .itemsAreMissing : nil)
            }
        }
    }

    /// The file under each of these names.
    func files(_ names: [String]) throws -> [ino_t?] { try names.map { disk[try path($0)] } }

    /// Another program has put another file there.
    func replace(_ file: String) throws { disk[try path(file)] = 1_000_000 }

    /// Those that are done, or stayed under a temporary name, have moved, all at once.
    override func end(_ id: JobID, _ items: [JobItem], _ state: JobState = .completed) {
        let moved = items.compactMap { item -> (VFSPath, VFSPath)? in
            guard let source = item.source?.path, let to = item.state == .done ? item.place : item.resultPath
            else { return nil }
            return (source, to)
        }
        let files = moved.map { disk[$0.0] }
        for (source, _) in moved { disk[source] = nil }
        for ((_, to), file) in zip(moved, files) { disk[to] = file }
        super.end(id, items, state)
    }

    /// A batch rename of the user from its submit until it can be undone.
    func rename(_ items: [JobItem], _ pairs: [RenamePair], _ state: JobState = .completed) async throws {
        try await run(.renameBatch(directory: try location("f"), renames: pairs), items, state)
        try await until { undo.undo != nil }
    }

    func endRun(_ id: JobID, _ items: [JobItem], _ state: JobState = .completed) async throws {
        end(id, items, state)
        try await until { !undo.isUnderWay }
        try await settle()
    }
}

private func path(_ file: String) throws -> VFSPath { try location("f", file).path }

private func pairs(_ names: [(String, String)]) -> [RenamePair] {
    names.map { RenamePair(from: name($0.0), to: name($0.1)) }
}

private func reversed(_ names: [(String, String)]) -> [(String, String)] { names.map { ($0.1, $0.0) } }

/// The engine keeps a temporary name in its journal and not in `resultPath`. Here `result` tells the disk of the test where
/// the file of an item is that is not done, and Undo must not go by it.
private func item(
    _ from: String, _ to: String, result: String? = nil, state: JobItem.State = .done, error: VFSError? = nil
) throws -> JobItem {
    JobItem(
        id: 0, jobID: UUID(), kind: .file, action: .rename, source: try location("f", from),
        destination: try location("f", to), size: 0, bytesDone: 0, state: state, lastError: error, conflict: nil,
        resultPath: try result.map(path), resultSnapshot: nil, wasServerSide: true, verification: .notRun,
        warnings: [], previousAttributes: nil)
}

private func items(_ names: [(String, String)]) throws -> [JobItem] { try names.map { try item($0.0, $0.1) } }

private func undoSpec(_ names: [(String, String)]) throws -> JobSpec {
    JobSpec(operation: .renameBatch(directory: try location("f"), renames: pairs(names)), origin: .undo)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_UndoBatchRename {
    /// Undo, then redo, then undo again: each name has its own file back every time.
    private func goesBackAndIsDoneAgain(_ names: [String], _ renames: [(String, String)]) async throws {
        let bench = try Bench(names)
        let all = names + renames.map(\.1).filter { !names.contains($0) }
        let before = try bench.files(all)
        try await bench.rename(try items(renames), pairs(renames))
        let after = try bench.files(all)
        #expect(bench.undo.undo == UndoOffer(kind: .rename, count: renames.count))

        let undone = try await bench.press(.undo)
        #expect(bench.specs.count == 2)
        #expect(bench.specs.last == (try undoSpec(reversed(renames))))
        try await bench.endRun(undone, try items(reversed(renames)))
        #expect(try bench.files(all) == before)
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .rename, count: renames.count))

        let redone = try await bench.press(.redo)
        #expect(bench.specs.count == 3 && bench.specs.last == bench.specs.first)
        try await bench.endRun(redone, try items(renames))
        #expect(try bench.files(all) == after)
        #expect(bench.undo.redo == nil && bench.undo.undo == UndoOffer(kind: .rename, count: renames.count))

        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try undoSpec(reversed(renames))))
    }

    /// A swap, a cycle of three, an open chain and a change of case only.
    @Test func aMixedBatchIsOneStep() async throws {
        try await goesBackAndIsDoneAgain(
            ["a", "b", "c", "d", "e", "1", "2", "name"],
            [
                ("a", "b"), ("b", "a"), ("c", "d"), ("d", "e"), ("e", "c"), ("1", "2"), ("2", "3"),
                ("name", "NAME"),
            ])
    }

    /// A file that stayed under its temporary name has a result path, and is in neither direction.
    @Test func onlyWhatIsDoneOfABatchIsUndone() async throws {
        let bench = try Bench(["a", "b", "c", "d"])
        try await bench.rename(
            [
                item("a", "w"),
                item("b", "x", result: ".cfm-rename-1", state: .failed, error: .permissionDenied(.root)),
                item("c", "y", result: ".cfm-rename-2", state: .cancelled),
                item("d", "z", state: .skipped),
            ], pairs([("a", "w"), ("b", "x"), ("c", "y"), ("d", "z")]), .completedWithErrors)
        #expect(bench.undo.undo == UndoOffer(kind: .rename, count: 1))
        let undone = try await bench.press(.undo)
        #expect(bench.specs.last == (try undoSpec([("w", "a")])))
        try await bench.endRun(undone, [try item("w", "a")])
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .rename, count: 1))
        _ = try await bench.press(.redo)
        #expect(
            bench.specs.last?.operation
                == .renameBatch(directory: try location("f"), renames: pairs([("a", "w")])))
    }

    @Test func whatFailedInAnUndoCanBeUndoneAgain() async throws {
        let bench = try Bench(["a", "b"])
        try await bench.rename(try items([("a", "x"), ("b", "y")]), pairs([("a", "x"), ("b", "y")]))
        let refused = VFSError.permissionDenied(try path("y"))
        try await bench.endRun(
            try await bench.press(.undo), [item("x", "a"), item("y", "b", state: .failed, error: refused)],
            .completedWithErrors)
        #expect(bench.undo.undo == UndoOffer(kind: .rename, count: 1) && bench.undo.redo == nil)
        let again = try await bench.press(.undo)
        #expect(bench.specs.last == (try undoSpec([("y", "b")])))
        try await bench.endRun(again, [try item("y", "b")])
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .rename, count: 2))
        _ = try await bench.press(.redo)
        #expect(bench.specs.last == bench.specs.first)
    }

    /// The undo of a swap could not finish one member, which stayed under its temporary name.
    @Test func redoTakesOnlyWhatCameBack() async throws {
        let bench = try Bench(["a", "b", "c"])
        let renames = [("a", "b"), ("b", "a"), ("c", "z")]
        try await bench.rename(try items(renames), pairs(renames))
        try await bench.endRun(
            try await bench.press(.undo),
            [
                item("b", "a"),
                item("a", "b", result: ".cfm-rename-1", state: .failed, error: .permissionDenied(.root)),
                item("z", "c"),
            ], .completedWithErrors)
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .rename, count: 2))
        _ = try await bench.press(.redo)
        #expect(
            bench.specs.last?.operation
                == .renameBatch(directory: try location("f"), renames: pairs([("a", "b"), ("c", "z")])))
    }

    /// The other member of the swap keeps its place in the step, as its own path still has its own file.
    @Test func aMemberOfASwapThatWasReplacedIsLeftOut() async throws {
        let bench = try Bench(["a", "b"])
        let renames = [("a", "b"), ("b", "a")]
        try await bench.rename(try items(renames), pairs(renames))
        try bench.replace("b")
        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try undoSpec([("a", "b")])))
    }

    @Test func aBatchOnAServerIsNoStep() async throws {
        let bench = try Bench(["a", "b"])
        let server = try location("f", in: .connection(UUID()))
        let id = try await bench.transfers.submit(
            JobSpec(operation: .renameBatch(directory: server, renames: pairs([("a", "b"), ("b", "a")]))),
            from: bench.window.id)
        await bench.transfers.listed()
        bench.end(id, try items([("a", "b"), ("b", "a")]))
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo == nil)
    }

    /// The time limit is what fails if the step, or one of its jobs, takes more than linear time.
    @Test func tenThousandNamesGoBackAndAreDoneAgain() async throws {
        let names = (0..<10_000).map { "\($0)" }
        try await goesBackAndIsDoneAgain(names, names.indices.map { (names[$0], "\($0 + 1)") })
    }
}
