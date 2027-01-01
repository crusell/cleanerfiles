import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window, an engine that takes every job at once and ends it when the test says so, and a disk of file numbers for
/// one local folder. The look at the disk counts an item as there only with the number that the step has for its path.
@MainActor private final class Bench {
    private(set) var specs: [JobSpec] = []
    private var jobs: [Job] = []
    private var items: [JobID: [JobItem]] = [:]
    private var revision: UInt64 = 0
    /// Which file is under which path.
    private(set) var disk: [VFSPath: ino_t] = [:]
    let transfers: TransferQueueModel
    let window: WindowModel

    var undo: UndoModel { window.undo }

    /// The folder has one file under each of these names.
    init(_ names: [String]) throws {
        @MainActor final class Link { weak var bench: Bench? }
        let link = Link()
        transfers = TransferQueueModel(
            engine: JobEngine(
                send: { try await link.bench!.answer($0) },
                status: { JobEngineDouble.running }, renewSession: {}, allowRelaunch: {}))
        let root = Location(fileSystem: .local, path: .root)
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)),
            transfers: transfers)
        for (index, file) in names.enumerated() { disk[try path(file)] = ino_t(index + 1) }
        link.bench = self
        undo.readNumbers = { paths in
            await MainActor.run {
                var numbers: [VFSPath: FileNumber] = [:]
                for path in paths { numbers[path] = link.bench?.disk[path].map { FileNumber(device: 1, inode: $0) } }
                return numbers
            }
        }
        undo.look = { needs in
            await MainActor.run {
                let missing = Set(
                    needs.items.filter { item in
                        item.number == nil || link.bench?.disk[item.path] != item.number?.inode
                    }.map(\.path))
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

    private func answer(_ request: Request) async throws -> Reply {
        switch request {
        case .submit(let spec):
            let id = UUID()
            specs.append(spec)
            var job = transferJob(id, .running)
            job.spec = spec
            jobs.append(job)
            return .jobID(id)
        case .listJobs: return .jobs(jobs)
        case .jobItems(let id, _): return .jobItems(JobItemPage(items: items[id] ?? [], hasMore: false))
        default: return .done
        }
    }

    /// The job ends with these items. Those that are done, or stayed under a temporary name, have moved, all at once.
    func end(_ id: JobID, _ items: [JobItem], _ state: JobState = .completed) {
        let moved = items.compactMap { item -> (VFSPath, VFSPath)? in
            guard let source = item.source?.path, let to = item.state == .done ? item.place : item.resultPath
            else { return nil }
            return (source, to)
        }
        let files = moved.map { disk[$0.0] }
        for (source, _) in moved { disk[source] = nil }
        for ((_, to), file) in zip(moved, files) { disk[to] = file }
        revision += 1
        self.items[id] = items.enumerated().map { index, item in
            var item = item
            (item.id, item.jobID) = (JobItemID(index), id)
            return item
        }
        let index = jobs.firstIndex { $0.id == id }!
        jobs[index].state = state
        jobs[index].revision = revision
        _ = transfers.receive(transferChange(id, state, revision: revision))
    }

    /// For what is not expected to happen, and for the looks at the disk that follow a change.
    func settle() async throws {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(3))
            await mainActorTurns()
        }
    }

    /// The time limit of the suite ends a wait for what does not come.
    func wait(until condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(3)) }
        try await settle()
    }

    /// A batch rename of the user from its submit to its end.
    func rename(_ items: [JobItem], _ pairs: [RenamePair], _ state: JobState = .completed) async throws {
        let spec = JobSpec(operation: .renameBatch(directory: try location("f"), renames: pairs))
        let id = try await transfers.submit(spec, from: window.id)
        await transfers.listed()
        end(id, items, state)
    }

    /// Presses the key, and returns the job that came of it.
    func press(_ command: Command) async throws -> JobID {
        let count = jobs.count
        window.perform(command)
        try await wait { jobs.count > count }
        try #require(jobs.count == count + 1)
        return jobs[count].id
    }

    func endRun(_ id: JobID, _ items: [JobItem], _ state: JobState = .completed) async throws {
        end(id, items, state)
        try await wait { !undo.isUnderWay }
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
        try await bench.wait { bench.undo.undo != nil }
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

    @Test func aSwapAndACycleAreOneStep() async throws {
        try await goesBackAndIsDoneAgain(
            ["a", "b", "c", "d", "e"], [("a", "b"), ("b", "a"), ("c", "d"), ("d", "e"), ("e", "c")])
    }

    @Test func anOpenChainIsReversed() async throws {
        try await goesBackAndIsDoneAgain(["1", "2"], [("1", "2"), ("2", "3")])
    }

    @Test func aCaseOnlyRenameIsReversed() async throws {
        try await goesBackAndIsDoneAgain(["a"], [("a", "A")])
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
        try await bench.wait { bench.undo.undo != nil }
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
        try await bench.wait { bench.undo.undo != nil }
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
        try await bench.wait { bench.undo.undo != nil }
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
        try await bench.wait { bench.undo.undo != nil }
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
