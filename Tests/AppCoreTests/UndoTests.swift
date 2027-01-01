import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window, and an engine that takes every job at once and ends it when the test says so.
@MainActor class UndoBench {
    private(set) var specs: [JobSpec] = []
    private var jobs: [Job] = []
    var ids: [JobID] { jobs.map(\.id) }
    private var items: [JobID: [JobItem]] = [:]
    private var revision: UInt64 = 0
    var submitError: VFSError?
    /// The engine answers a submit after this.
    var onSubmit: ((JobID) async throws -> Void)?
    var listError: VFSError?
    /// The engine gives the items of a job after this.
    var onItems: ((JobID) async throws -> Void)?
    let transfers: TransferQueueModel
    let window: WindowModel
    private let obstacle = Recorder<UndoObstacle?>()
    private let gone = Recorder<Set<VFSPath>>()
    private let away = Recorder<Set<VFSPath>>()
    /// The disk answers after this.
    let onLook = Recorder<@Sendable (UndoNeeds) async -> Void>()

    var undo: UndoModel { window.undo }

    init() throws {
        @MainActor final class Link { weak var bench: UndoBench? }
        let link = Link()
        transfers = TransferQueueModel(
            engine: JobEngine(
                send: { try await link.bench!.answer($0) },
                status: { JobEngineDouble.running }, renewSession: {}, allowRelaunch: {}))
        let root = Location(fileSystem: .local, path: .root)
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)),
            transfers: transfers, staging: DropStaging(directory: URL(filePath: "/Drops")))
        link.bench = self
        undo.look = { [obstacle, gone, away, onLook] needs in
            await onLook.values.last?(needs)
            let items = Set(needs.items.map(\.path))
            let gone = items.intersection(gone.values.last ?? [])
            let missing = gone.union(items.intersection(away.values.last ?? []))
            return UndoFinding(
                missing: missing, gone: gone,
                obstacle: missing == items ? .itemsAreMissing : obstacle.values.last ?? nil)
        }
    }

    /// What the disk says from now on.
    func setObstacle(_ new: UndoObstacle?) { obstacle.append(new) }

    /// These items do not exist from now on.
    func setGone(_ paths: [String]...) throws { gone.append(Set(try paths.map { try place($0) })) }

    /// These items are not there now, and can come back.
    func setAway(_ paths: [String]...) throws { away.append(Set(try paths.map { try place($0) })) }

    private func answer(_ request: Request) async throws -> Reply {
        switch request {
        case .submit(let spec):
            if let submitError { throw submitError }
            let id = UUID()
            specs.append(spec)
            var job = transferJob(id, .running)
            job.spec = spec
            jobs.append(job)
            try await onSubmit?(id)
            return .jobID(id)
        case .listJobs:
            if let listError { throw listError }
            return .jobs(jobs)
        case .jobItems(let id, _):
            try await onItems?(id)
            return .jobItems(JobItemPage(items: items[id] ?? [], hasMore: false))
        default: return .done
        }
    }

    /// The job ends with these items.
    func end(_ id: JobID, _ items: [JobItem], _ state: JobState = .completed) {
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

    /// The user has removed it from the list.
    func forget(_ id: JobID) { jobs.removeAll { $0.id == id } }

    func settle() async throws {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(3))
            await mainActorTurns()
        }
    }

    /// A job of the user from its submit to its end.
    @discardableResult
    func run(
        _ operation: JobSpec.Operation, _ items: [JobItem], _ state: JobState = .completed,
        _ policy: ConflictPolicy = .ask, from window: WindowID? = nil
    ) async throws -> JobID {
        let spec = JobSpec(operation: operation, conflictPolicy: policy)
        let id = try await transfers.submit(spec, from: window ?? self.window.id)
        await transfers.listed()
        end(id, items, state)
        try await settle()
        return id
    }

    /// Presses the key, and returns the job that came of it.
    func press(_ command: Command) async throws -> JobID {
        let count = jobs.count
        window.perform(command)
        try await until { jobs.count > count }
        try await settle()
        try #require(jobs.count == count + 1)
        return jobs[count].id
    }

    func reason(_ command: Command) -> CommandState.DisabledReason? { window.state(of: command).disabledReason }
}

private typealias Bench = UndoBench

private func place(_ names: [String]) throws -> VFSPath { try VFSPath(components: names.map(name)) }

private func item(
    _ action: JobItem.Action, _ from: [String], _ to: [String]? = nil, result: [String]? = nil,
    state: JobItem.State = .done, kind: JobItem.Kind = .file, error: VFSError? = nil,
    decision: ConflictDecision? = nil
) throws -> JobItem {
    return JobItem(
        id: 0, jobID: UUID(), kind: kind, action: action,
        source: Location(fileSystem: .local, path: try place(from)),
        destination: try to.map { Location(fileSystem: .local, path: try place($0)) }, size: 0, bytesDone: 0,
        state: state, lastError: error,
        conflict: decision.map { JobItem.ItemConflict(kind: .directoryExists, decision: $0) },
        resultPath: try result.map(place), resultSnapshot: nil, wasServerSide: true, verification: .notRun,
        warnings: [], previousAttributes: nil)
}

private func move(_ names: String..., in fileSystem: FileSystemID = .local) throws -> JobSpec.Operation {
    .move(
        sources: try names.map { SourceRef(location: try location("a", $0)) },
        destinationDirectory: try location("b", in: fileSystem))
}

private func back(_ sources: [SourceRef], to folder: String) throws -> JobSpec {
    JobSpec(operation: .move(sources: sources, destinationDirectory: try location(folder)), origin: .undo)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Undo {
    // MARK: - Reverse jobs

    /// A prepared move can replace without a question. What it would replace now need not be the same item.
    @Test func redoAsksAboutWhatIsThere() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [try item(.moveByRename, ["a", "x"], ["b", "x"])], .completed, .overwrite)
        let undone = try await bench.press(.undo)
        bench.end(undone, [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        _ = try await bench.press(.redo)
        #expect(bench.specs.map(\.conflictPolicy) == [.overwrite, .ask, .ask])
    }

    /// They would go back to a folder that is hidden and no longer there.
    @Test func promisedFilesAreNoStep() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [try item(.moveByRename, ["a", "x"], ["b", "x"])])
        let staged = SourceRef(location: try location("Drops", "ID", "photo"))
        try await bench.run(
            .move(sources: [staged], destinationDirectory: try location("b")),
            [try item(.moveByRename, ["Drops", "ID", "photo"], ["b", "photo"])])
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1))
        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "x"))], to: "a")))
    }

    @Test func aMoveGoesBackAndIsDoneAgain() async throws {
        let bench = try Bench()
        #expect(bench.reason(.undo) == .nothingToUndo && bench.reason(.redo) == .nothingToUndo)
        // The second one was kept beside an item of the same name.
        try await bench.run(
            try move("x", "y"),
            [
                item(.moveByRename, ["a", "x"], ["b", "x"]),
                item(.moveByRename, ["a", "y"], ["b", "y"], result: ["b", "y 2"], decision: .keepBoth),
            ])
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 2))
        #expect(bench.reason(.undo) == nil && bench.reason(.redo) == .nothingToUndo)

        let undone = try await bench.press(.undo)
        #expect(
            bench.specs.last
                == (try back(
                    [
                        SourceRef(location: location("b", "x")),
                        SourceRef(location: location("b", "y 2"), newName: name("y")),
                    ], to: "a")))
        #expect(bench.reason(.undo) == .undoIsUnderWay)
        bench.end(
            undone,
            [try item(.moveByRename, ["b", "x"], ["a", "x"]), try item(.moveByRename, ["b", "y 2"], ["a", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .move, count: 2))

        let redone = try await bench.press(.redo)
        #expect(bench.specs.last == bench.specs.first)
        // This time there is another name.
        bench.end(redone, [try item(.moveByRename, ["a", "x"], ["b", "x"], result: ["b", "x 2"])])
        try await bench.settle()
        #expect(bench.undo.redo == nil && bench.undo.undo == UndoOffer(kind: .move, count: 1))
        _ = try await bench.press(.undo)
        #expect(
            bench.specs.last
                == (try back([SourceRef(location: location("b", "x 2"), newName: name("x"))], to: "a")))
    }

    @Test func aRenameIsReversed() async throws {
        let bench = try Bench()
        let pair = RenamePair(from: name("old"), to: name("new"))
        try await bench.run(
            .renameBatch(directory: try location("a"), renames: [pair]), [item(.rename, ["a", "old"], ["a", "new"])])
        #expect(bench.undo.undo?.kind == .rename)
        _ = try await bench.press(.undo)
        #expect(
            bench.specs.last
                == JobSpec(
                    operation: .renameBatch(
                        directory: try location("a"), renames: [RenamePair(from: name("new"), to: name("old"))]),
                    origin: .undo))
    }

    /// Results of a search can be from several folders. An item without a known place in the Trash stays there.
    @Test func whatIsInTheTrashGoesBackToWhereItWas() async throws {
        let bench = try Bench()
        let targets = [try location("a", "x"), try location("c", "x"), try location("a", "lost")]
        try await bench.run(
            .trash(targets: targets),
            [
                item(.trash, ["a", "x"], result: ["T", "x"]), item(.trash, ["c", "x"], result: ["T", "x 2"]),
                item(.trash, ["a", "lost"]),
            ])
        #expect(bench.undo.undo == UndoOffer(kind: .trash, count: 2))
        bench.window.perform(.undo)
        try await bench.settle()
        #expect(
            Array(bench.specs.dropFirst()) == [
                try back([SourceRef(location: location("T", "x"))], to: "a"),
                try back([SourceRef(location: location("T", "x 2"), newName: name("x"))], to: "c"),
            ])
    }

    /// What was in the other folder before must not move along, and what is below a folder moves with it.
    @Test func aMergedFolderAndItsContentStay() async throws {
        let bench = try Bench()
        let merged = try item(.copy, ["a", "x"], ["b", "x"], kind: .directory, decision: .merge)
        let child = try item(.moveByRename, ["a", "x", "inner"], ["b", "x", "inner"])
        try await bench.run(try move("x"), [merged, child])
        #expect(bench.undo.undo == nil)
        try await bench.run(
            try move("x", "y"), [merged, child, item(.moveByRename, ["a", "y"], ["b", "y"], kind: .directory)])
        #expect(bench.undo.undo?.count == 1)
    }

    // MARK: - What can be undone

    @Test func onlyLocalMovesRenamesAndTrashOfThisWindowAreRemembered() async throws {
        let bench = try Bench()
        let server = FileSystemID.connection(UUID())
        let done = try item(.moveByRename, ["a", "x"], ["b", "x"])
        let sources = [SourceRef(location: try location("a", "x"))]
        let others: [JobSpec.Operation] = [
            .copy(sources: sources, destinationDirectory: try location("b")),
            .delete(targets: [try location("a", "x")]),
            try move("x", in: server),
            .move(
                sources: [SourceRef(location: try location("a", "x", in: server))],
                destinationDirectory: try location("b")),
            .trash(targets: [try location("a", "x", in: server)]),
            .renameBatch(
                directory: try location("a", in: server), renames: [RenamePair(from: name("x"), to: name("y"))]),
            .makeDirectory(at: try location("a", "x")),
        ]
        for operation in others {
            try await bench.run(operation, [done])
            #expect(bench.undo.undo == nil, "\(operation)")
        }
        try await bench.run(try move("x"), [done], from: UUID())
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"], state: .failed)], .failed)
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"], state: .skipped)], .completed)
        #expect(bench.undo.undo == nil)
    }

    @Test func aCopyLeavesTheStepBeforeIt() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        try await bench.run(
            .copy(sources: [], destinationDirectory: try location("b")), [item(.copy, ["a", "y"], ["b", "y"])])
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1))
    }

    @Test func thereAreTwentyLevelsAndANewStepEndsRedo() async throws {
        let bench = try Bench()
        for index in 0..<21 {
            try await bench.run(
                try move("\(index)"), [item(.moveByRename, ["a", "\(index)"], ["b", "\(index)"])])
        }
        for index in (1..<21).reversed() {
            let job = try await bench.press(.undo)
            #expect(bench.specs.last == (try back([SourceRef(location: location("b", "\(index)"))], to: "a")))
            bench.end(job, [try item(.moveByRename, ["b", "\(index)"], ["a", "\(index)"])])
            try await bench.settle()
        }
        #expect(bench.reason(.undo) == .nothingToUndo)
        #expect(bench.reason(.redo) == nil)
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        #expect(bench.reason(.redo) == .nothingToUndo)
    }

    @Test func aClosedWindowForgetsItsSteps() async throws {
        let bench = try Bench()
        let windows = MainWindows(
            arguments: [], services: testServices(InMemoryFileSystem(id: .local)), transfers: bench.transfers
        ) { _ in }
        let window = windows.window(UUID())
        window.model.undo.look = { _ in UndoFinding() }
        try await bench.run(
            try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])], from: window.model.id)
        #expect(window.model.undo.undo != nil)
        window.willClose()
        #expect(window.model.undo.undo == nil && window.model.undo.redo == nil)
    }

    /// The user comes back from another app, or from another window.
    @Test func theWindowInFrontLooksAgain() async throws {
        let bench = try Bench()
        let windows = MainWindows(
            arguments: [], services: testServices(InMemoryFileSystem(id: .local)), transfers: bench.transfers
        ) { _ in }
        let window = windows.window(UUID())
        let obstacle = Recorder<UndoObstacle?>()
        window.model.undo.look = { _ in UndoFinding(obstacle: obstacle.values.last ?? nil) }
        try await bench.run(
            try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])], from: window.model.id)
        #expect(window.model.state(of: .undo) == .enabled)
        obstacle.append(.itemsAreMissing)
        window.didBecomeKey()
        try await bench.settle()
        #expect(window.model.state(of: .undo) == .disabled(.cannotUndo(.itemsAreMissing)))
    }

    // MARK: - Order of events

    /// The queue knows whose job it is only when the submit has returned.
    @Test func aJobThatEndsBeforeItsSubmitReturnsIsRemembered() async throws {
        let bench = try Bench()
        let done = try item(.moveByRename, ["a", "x"], ["b", "x"])
        bench.onSubmit = { [unowned bench] id in
            bench.end(id, [done])
            try await bench.settle()
            #expect(bench.transfers.job(id)?.job.state == .completed)
        }
        _ = try await bench.transfers.submit(JobSpec(operation: try move("x")), from: bench.window.id)
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1))
    }

    @Test func whatEndsDuringAnUndoComesAfterIt() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        let undone = try await bench.press(.undo)
        try await bench.run(.trash(targets: [try location("a", "y")]), [item(.trash, ["a", "y"], result: ["T", "y"])])
        #expect(bench.undo.undo?.kind == .move)
        bench.end(undone, [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        #expect(bench.undo.undo?.kind == .trash && bench.undo.redo == nil)
    }

    @Test func retryAddsToTheStep() async throws {
        let bench = try Bench()
        let first = try item(.moveByRename, ["a", "x"], ["b", "x"])
        let job = try await bench.run(
            try move("x", "y"),
            [first, item(.moveByRename, ["a", "y"], ["b", "y"], state: .failed, error: .permissionDenied(.root))],
            .completedWithErrors)
        #expect(bench.undo.undo?.count == 1)
        bench.end(job, [], .running)
        bench.end(job, [first, try item(.moveByRename, ["a", "y"], ["b", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo?.count == 2)
    }

    @Test func retryAddsToAStepBelowAnother() async throws {
        let bench = try Bench()
        let first = try item(.moveByRename, ["a", "x"], ["b", "x"])
        let second = try item(.moveByRename, ["a", "y"], ["b", "y"])
        let job = try await bench.run(try move("x", "y"), [first], .completedWithErrors)
        try await bench.run(.trash(targets: [try location("a", "z")]), [item(.trash, ["a", "z"], result: ["T", "z"])])
        bench.end(job, [], .running)
        bench.end(job, [first, second])
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .trash, count: 1))
        bench.end(try await bench.press(.undo), [try item(.moveByRename, ["T", "z"], ["a", "z"])])
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 2))
    }

    @Test func whatRetryDoesAfterTheUndoIsAStepOfItsOwn() async throws {
        let bench = try Bench()
        let first = try item(.moveByRename, ["a", "x"], ["b", "x"])
        let job = try await bench.run(try move("x", "y"), [first], .completedWithErrors)
        bench.end(try await bench.press(.undo), [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        bench.end(job, [], .running)
        bench.end(job, [first, try item(.moveByRename, ["a", "y"], ["b", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1) && bench.undo.redo == nil)
        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "y"))], to: "a")))
    }

    @Test func retryOfAnUndoCompletesIt() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        let undone = try await bench.press(.undo)
        let refused = VFSError.permissionDenied(try location("a").path)
        bench.end(
            undone, [try item(.moveByRename, ["b", "x"], ["a", "x"], state: .failed, error: refused)], .failed)
        try await bench.settle()
        #expect(bench.undo.undo?.count == 1)
        bench.end(undone, [], .running)
        bench.end(undone, [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .move, count: 1))
    }

    /// The items of the job are still on their way.
    @Test func anUndoThatIsFasterThanTheLastJobComesBeforeIt() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        bench.onItems = { [unowned bench] _ in
            bench.onItems = nil
            bench.window.perform(.undo)
            try await bench.settle()
        }
        try await bench.run(.trash(targets: [try location("a", "y")]), [item(.trash, ["a", "y"], result: ["T", "y"])])
        try await bench.settle()
        #expect(bench.undo.isUnderWay)
        bench.end(try #require(bench.transfers.order.last), [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        #expect(bench.undo.undo?.kind == .trash && bench.undo.redo == nil)
        bench.end(try await bench.press(.undo), [try item(.moveByRename, ["T", "y"], ["a", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo == nil)
    }

    @Test func aLostConnectionLosesNoStep() async throws {
        let bench = try Bench()
        bench.onItems = { [unowned bench] _ in
            bench.onItems = nil
            throw VFSError.connectionLost
        }
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        #expect(bench.undo.undo?.count == 1)

        // The engine has the job, and the row does not come.
        bench.listError = .connectionLost
        let undone = try await bench.press(.undo)
        #expect(bench.transfers.job(undone) == nil && bench.undo.isUnderWay)
        bench.listError = nil
        await bench.transfers.load()
        bench.end(undone, [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        try await bench.settle()
        #expect(bench.undo.redo?.count == 1 && !bench.undo.isUnderWay)
    }

    /// Redo would take what has the old name now, or what was in the folder before.
    @Test func whatWentBackOtherwiseIsNotRedone() async throws {
        let bench = try Bench()
        try await bench.run(
            .trash(targets: try ["x", "y", "z"].map { try location("a", $0) }),
            try ["x", "y", "z"].map { try item(.trash, ["a", $0], result: ["T", $0]) })
        bench.end(
            try await bench.press(.undo),
            [
                try item(.moveByRename, ["T", "x"], ["a", "x"], result: ["a", "x 2"], decision: .keepBoth),
                try item(.copy, ["T", "y"], ["a", "y"], kind: .directory, decision: .merge),
                try item(.moveByRename, ["T", "z"], ["a", "z"]),
            ])
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .trash, count: 1))
        _ = try await bench.press(.redo)
        #expect(bench.specs.last?.operation == .trash(targets: [try location("a", "z")]))
    }

    /// Clear Completed while the second of two jobs is still being submitted.
    @Test func aJobThatIsRemovedDuringTheSubmitsDoesNotBlockUndo() async throws {
        let bench = try Bench()
        try await bench.run(
            .trash(targets: [try location("a", "x"), try location("c", "y")]),
            [item(.trash, ["a", "x"], result: ["T", "x"]), item(.trash, ["c", "y"], result: ["T", "y"])])
        let (x, y) = (
            try item(.moveByRename, ["T", "x"], ["a", "x"]), try item(.moveByRename, ["T", "y"], ["c", "y"])
        )
        bench.onSubmit = { [unowned bench] _ in
            guard bench.ids.count == 3 else { return }
            let first = bench.ids[1]
            bench.end(first, [x])
            try await bench.settle()
            bench.forget(first)
            await bench.transfers.load()
        }
        bench.window.perform(.undo)
        try await bench.settle()
        try await bench.settle()
        bench.end(bench.ids.last!, [y])
        try await bench.settle()
        #expect(!bench.undo.isUnderWay)
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .trash, count: 2))
    }

    /// Clear Completed while the second of two jobs is running.
    @Test func aJobThatEndedAndWasRemovedStillCounts() async throws {
        let bench = try Bench()
        try await bench.run(
            .trash(targets: [try location("a", "x"), try location("c", "y")]),
            [item(.trash, ["a", "x"], result: ["T", "x"]), item(.trash, ["c", "y"], result: ["T", "y"])])
        bench.window.perform(.undo)
        try await bench.settle()
        let jobs = bench.ids.suffix(2)
        bench.end(jobs.first!, [try item(.moveByRename, ["T", "x"], ["a", "x"])])
        try await bench.settle()
        bench.forget(jobs.first!)
        await bench.transfers.load()
        try await bench.settle()
        let refused = VFSError.permissionDenied(try location("c").path)
        bench.end(
            jobs.last!, [try item(.moveByRename, ["T", "y"], ["c", "y"], state: .failed, error: refused)], .failed)
        try await bench.settle()
        #expect(bench.window.fileCommands.prompt?.kind == .undoFailed(.undo, names: ["y"], refused))
        #expect(bench.undo.undo == UndoOffer(kind: .trash, count: 1))
    }

    /// Results of a search can have a folder and what is in it. The folder goes back first.
    @Test func aFolderGoesBackBeforeWhatWasInIt() async throws {
        let bench = try Bench()
        try await bench.run(
            .trash(targets: [try location("a", "d", "y"), try location("a", "d")]),
            [
                item(.trash, ["a", "d", "y"], result: ["T", "y"]),
                item(.trash, ["a", "d"], result: ["T", "d"], kind: .directory),
            ])
        #expect(bench.undo.undo?.count == 2)
        let folder = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("T", "d"))], to: "a")))
        bench.end(folder, [try item(.moveByRename, ["T", "d"], ["a", "d"])])
        try await bench.settle()
        #expect(
            bench.specs.last
                == JobSpec(
                    operation: .move(
                        sources: [SourceRef(location: try location("T", "y"))],
                        destinationDirectory: try location("a", "d")), origin: .undo))
        bench.end(bench.ids.last!, [try item(.moveByRename, ["T", "y"], ["a", "d", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo?.count == 2)
    }

    /// Clear Completed also takes the row of an undo that has just ended.
    @Test func anUndoWhoseJobHasGoneDoesNotBlockTheNext() async throws {
        let bench = try Bench()
        for name in ["x", "y"] {
            try await bench.run(try move(name), [item(.moveByRename, ["a", name], ["b", name])])
        }
        let undone = try await bench.press(.undo)
        bench.forget(undone)
        await bench.transfers.load()
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1) && bench.undo.redo == nil)
    }

    // MARK: - What goes wrong

    @Test(arguments: [UndoObstacle.folderIsMissing, .itemsAreMissing, .needsOneVolume])
    func itIsDisabledWithTheReasonAndComesBack(obstacle: UndoObstacle) async throws {
        let bench = try Bench()
        bench.setObstacle(obstacle)
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        #expect(bench.reason(.undo) == .cannotUndo(obstacle))
        bench.window.perform(.undo)
        try await bench.settle()
        #expect(bench.specs.count == 1)

        bench.setObstacle(nil)
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.reason(.undo) == nil)
    }

    @Test func aStepWhoseItemsAreGoneMakesWay() async throws {
        let bench = try Bench()
        for name in ["x", "y", "z"] {
            try await bench.run(try move(name), [item(.moveByRename, ["a", name], ["b", name])])
        }
        try bench.setGone(["b", "y"], ["b", "z"])
        bench.undo.checkObstacles()
        try await bench.settle()
        bench.end(try await bench.press(.undo), [try item(.moveByRename, ["b", "x"], ["a", "x"])])
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "x"))], to: "a")))
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo != nil)
        // And the same for redo.
        try bench.setGone(["a", "x"])
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.undo.redo == nil)
    }

    /// Found out only when the user presses the key.
    @Test func itemsThatAreGoneAreNotInTheJobAndAreNamed() async throws {
        let bench = try Bench()
        try await bench.run(
            try move("x", "y"), try ["x", "y"].map { try item(.moveByRename, ["a", $0], ["b", $0]) })
        try bench.setGone(["b", "x"])
        let job = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "y"))], to: "a")))
        bench.end(job, [try item(.moveByRename, ["b", "y"], ["a", "y"])])
        try await bench.settle()
        #expect(
            bench.window.fileCommands.prompt?.kind
                == .undoFailed(.undo, names: ["x"], .notFound(try place(["b", "x"]))))
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .move, count: 1))

        bench.window.fileCommands.dismiss(try #require(bench.window.fileCommands.prompt).id)
        try bench.setGone(["a", "y"])
        bench.window.perform(.redo)
        try await bench.settle()
        #expect(bench.specs.count == 2 && bench.undo.redo == nil)
        #expect(bench.window.fileCommands.prompt?.kind == .cannotUndo(.redo, .itemsAreMissing))
    }

    /// Another item can be in the place of one that is away.
    @Test func whatIsNotThereStaysInTheStepAndNotInTheJob() async throws {
        let bench = try Bench()
        try await bench.run(
            try move("x", "y"), try ["x", "y"].map { try item(.moveByRename, ["a", $0], ["b", $0]) })
        try bench.setAway(["b", "x"])
        let job = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "y"))], to: "a")))
        bench.end(job, [try item(.moveByRename, ["b", "y"], ["a", "y"])])
        try await bench.settle()
        #expect(
            bench.window.fileCommands.prompt?.kind
                == .undoFailed(.undo, names: ["x"], .notFound(try place(["b", "x"]))))
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1, obstacle: .itemsAreMissing))
        try bench.setAway()
        bench.undo.checkObstacles()
        try await bench.settle()
        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "x"))], to: "a")))
    }

    @Test func aPausedJobDoesNotStopTheRestFromGoingBack() async throws {
        let bench = try Bench()
        try await bench.run(
            try move("x", "y"), try ["x", "y"].map { try item(.moveByRename, ["a", $0], ["b", $0]) })
        _ = try await bench.transfers.submit(JobSpec(operation: try move("z")), from: bench.window.id)
        await bench.transfers.listed()
        try bench.setGone(["b", "x"])
        let job = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "y"))], to: "a")))
        bench.end(job, [try item(.moveByRename, ["b", "y"], ["a", "y"])])
        try await bench.settle()
        // The paused job can still have it.
        #expect(bench.undo.undo?.count == 1)
    }

    /// The engine has the job, and its row is still to come.
    @Test func nothingIsDroppedBeforeTheRowOfAJobIsThere() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        bench.listError = .connectionLost
        let second = try await bench.transfers.submit(JobSpec(operation: try move("x")), from: bench.window.id)
        try await bench.settle()
        #expect(bench.transfers.job(second) == nil)
        try bench.setGone(["b", "x"])
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.undo.undo?.count == 1)
    }

    /// By Clear Completed before the reply to its submit, or with the journal of an engine that crashed.
    @Test(arguments: [false, true])
    func aJobThatNeverGetsARowKeepsNoStep(isRemovedBeforeTheReply: Bool) async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        if isRemovedBeforeTheReply {
            bench.onSubmit = { [unowned bench] id in
                bench.end(id, [], .cancelled)
                try await bench.settle()
                bench.forget(id)
                await bench.transfers.load()
            }
        } else {
            bench.listError = .connectionLost
        }
        let second = try await bench.transfers.submit(JobSpec(operation: try move("y")), from: bench.window.id)
        try await bench.settle()
        if !isRemovedBeforeTheReply {
            bench.forget(second)
            bench.listError = nil
            await bench.transfers.load()
        }
        try bench.setGone(["b", "x"])
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.undo.undo == nil)
    }

    @Test func theSecondRoundDoesNotWaitForWhatIsMissing() async throws {
        let bench = try Bench()
        try await bench.run(
            .trash(targets: [try location("a", "d", "y"), try location("a", "d"), try location("a", "z")]),
            [
                item(.trash, ["a", "d", "y"], result: ["T", "y"]),
                item(.trash, ["a", "d"], result: ["T", "d"], kind: .directory),
                item(.trash, ["a", "z"], result: ["T", "z"]),
            ])
        try bench.setAway(["T", "z"])
        let folder = try await bench.press(.undo)
        bench.end(folder, [try item(.moveByRename, ["T", "d"], ["a", "d"])])
        try await bench.settle()
        #expect(bench.ids.count == 3 && bench.window.fileCommands.prompt == nil)
        bench.end(bench.ids.last!, [try item(.moveByRename, ["T", "y"], ["a", "d", "y"])])
        try await bench.settle()
        #expect(bench.undo.undo?.count == 1)
        #expect(
            bench.window.fileCommands.prompt?.kind
                == .undoFailed(.undo, names: ["z"], .notFound(try place(["T", "z"]))))
    }

    /// The volume of the next step takes its time, and the menu must not name the one that was dropped.
    @Test func theNextStepIsOfferedAtOnce() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        try await bench.run(.trash(targets: [try location("a", "y")]), [item(.trash, ["a", "y"], result: ["T", "y"])])
        let x = try place(["b", "x"])
        bench.onLook.append { needs in
            guard needs.items.contains(where: { $0.path == x }) else { return }
            try? await Task.sleep(for: .seconds(60))
        }
        try bench.setGone(["T", "y"])
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.undo.undo?.kind == .move)
        bench.onLook.append { _ in }
        bench.undo.checkObstacles()
    }

    /// The second job has moved on what the first one moved. Undoing the second brings it back for the first.
    @Test func nothingIsDroppedWhileAJobOfTheWindowMovesItems() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        let second = try await bench.transfers.submit(
            JobSpec(
                operation: .move(
                    sources: [SourceRef(location: try location("b", "x"))], destinationDirectory: try location("c"))),
            from: bench.window.id)
        await bench.transfers.listed()
        try bench.setGone(["b", "x"])
        bench.undo.checkObstacles()
        try await bench.settle()
        #expect(bench.undo.undo?.count == 1)
        // The items of the job are still on their way, and the window comes to the front.
        bench.onItems = { [unowned bench] _ in
            bench.undo.checkObstacles()
            try await bench.settle()
        }
        bench.end(second, [try item(.moveByRename, ["b", "x"], ["c", "x"])])
        try await bench.settle()
        try await bench.settle()
        let undone = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("c", "x"))], to: "b")))
        bench.undo.checkObstacles()
        try bench.setGone()
        bench.end(undone, [try item(.moveByRename, ["c", "x"], ["b", "x"])])
        try await bench.settle()
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 1))
        _ = try await bench.press(.undo)
        #expect(bench.specs.last == (try back([SourceRef(location: location("b", "x"))], to: "a")))
    }

    /// Another app has changed the folder since it was looked at.
    @Test func whatIsFoundOutLateIsSaid() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        bench.setObstacle(.needsOneVolume)
        #expect(bench.reason(.undo) == nil)
        bench.window.perform(.undo)
        try await bench.settle()
        #expect(bench.specs.count == 1)
        #expect(bench.window.fileCommands.prompt?.kind == .cannotUndo(.undo, .needsOneVolume))
        #expect(bench.reason(.undo) == .cannotUndo(.needsOneVolume))
    }

    /// What is left can be tried again, and what no longer exists is not.
    @Test func itemsThatFailAreNamedAndStay() async throws {
        let bench = try Bench()
        try await bench.run(
            try move("x", "y", "z"), try ["x", "y", "z"].map { try item(.moveByRename, ["a", $0], ["b", $0]) })
        func back(_ name: String, _ error: VFSError? = nil) throws -> JobItem {
            try item(.moveByRename, ["b", name], ["a", name], state: error == nil ? .done : .failed, error: error)
        }
        let refused = VFSError.permissionDenied(try location("a").path)
        var job = try await bench.press(.undo)
        bench.end(job, try ["x", "y", "z"].map { try back($0, refused) }, .failed)
        try await bench.settle()
        #expect(bench.window.fileCommands.prompt?.kind == .undoFailed(.undo, names: ["x", "y", "z"], refused))
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 3) && bench.undo.redo == nil)

        job = try await bench.press(.undo)
        bench.end(job, [try back("x"), try back("y", refused), try back("z", refused)], .completedWithErrors)
        try await bench.settle()
        #expect(bench.undo.undo == UndoOffer(kind: .move, count: 2) && bench.undo.redo == nil)

        job = try await bench.press(.undo)
        bench.end(
            job, [try back("y"), try back("z", .notFound(location("b", "z").path))], .completedWithErrors)
        try await bench.settle()
        #expect(bench.undo.undo == nil && bench.undo.redo == UndoOffer(kind: .move, count: 2))
        // Another z can be there by now.
        _ = try await bench.press(.redo)
        #expect(bench.specs.last?.operation == (try move("x", "y")))
    }

    @Test func aRefusedSubmitIsSaidAndCanBeTriedAgain() async throws {
        let bench = try Bench()
        try await bench.run(try move("x"), [item(.moveByRename, ["a", "x"], ["b", "x"])])
        bench.submitError = .connectionLost
        bench.window.perform(.undo)
        try await bench.settle()
        #expect(bench.window.fileCommands.prompt?.kind == .undoFailed(.undo, names: [], .connectionLost))
        #expect(bench.reason(.undo) == nil)
        bench.submitError = nil
        _ = try await bench.press(.undo)
    }

    // MARK: - The disk

    @Test(
        .scratchDirectory(
            in: try! DiskFileSystem.path(FileManager.default.temporaryDirectory.path), on: { DiskFileSystem() }))
    func theDiskSaysWhatIsMissing() async throws {
        let (disk, root) = (DiskFileSystem(), try #require(ScratchDirectory.current).path)
        for folder in ["from", "to"] { try await disk.createDirectory(root.appending(folder)) }
        try await disk.writeFile(root.appending("to").appending("x"), Data())
        func needs(_ items: [String], to target: VFSPath) throws -> UndoNeeds {
            UndoNeeds(
                items: try items.map { UndoNeeds.Item(path: try root.appending("to").appending($0)) },
                folders: [UndoNeeds.Folders(source: try root.appending("to"), target: target)])
        }
        let from = try root.appending("from")
        func look(_ items: [String], to target: VFSPath) async throws -> UndoFinding {
            await (try needs(items, to: target)).look()
        }
        let gone = try root.appending("to").appending("gone")
        #expect(try await look(["x"], to: from) == UndoFinding())
        // One that is left is enough.
        #expect(try await look(["gone", "x"], to: from) == UndoFinding(missing: [gone], gone: [gone]))
        #expect(
            try await look(["gone"], to: from)
                == UndoFinding(missing: [gone], gone: [gone], obstacle: .itemsAreMissing))
        #expect(try await look(["x"], to: root.appending("gone")).obstacle == .folderIsMissing)
        #expect(try await look(["x"], to: DiskFileSystem.path("/dev")).obstacle == .needsOneVolume)
    }

    @Test(
        .scratchDirectory(
            in: try! DiskFileSystem.path(FileManager.default.temporaryDirectory.path), on: { DiskFileSystem() }))
    func theDiskTellsAnotherItemFromTheOneThatWasThere() async throws {
        let (disk, root) = (DiskFileSystem(), try #require(ScratchDirectory.current).path)
        let folder = try root.appending("to")
        let (x, link) = (try folder.appending("x"), try folder.appending("link"))
        try await disk.createDirectory(folder)
        try await disk.writeFile(x, Data())
        #expect(symlink("x", DiskFileSystem.filePath(link)) == 0)
        let numbers = await FileNumber.read([x, link, try folder.appending("gone")])
        #expect(numbers.count == 2 && numbers[x] != numbers[link])
        func look(_ path: VFSPath, _ number: FileNumber?) async -> UndoFinding {
            await UndoNeeds(items: [UndoNeeds.Item(path: path, number: number)]).look()
        }
        let number = try #require(numbers[x])
        #expect(await look(x, number) == UndoFinding())
        #expect(await look(link, numbers[link]) == UndoFinding())
        // exFAT, for example, gives an empty file another number when it changes. So the numbers of such a volume are not used.
        let device = try DiskFileSystem.path("/dev/null")
        let unstable = try #require(await FileNumber.read([device])[device])
        #expect(unstable.inode == nil)
        #expect(await look(x, FileNumber(device: number.device, inode: nil)) == UndoFinding())
        // The volume is still known by it.
        let absent = try folder.appending("absent")
        #expect(
            await look(absent, unstable) == UndoFinding(missing: [absent], obstacle: .itemsAreMissing))
        // What could not be read does not count against it.
        #expect(await look(x, nil) == UndoFinding())

        // The volume came back with another device number, or another volume is in its place.
        let elsewhere = FileNumber(device: number.device + 1, inode: number.inode)
        #expect(await look(x, elsewhere) == UndoFinding())
        #expect(await look(link, elsewhere) == UndoFinding(missing: [link], obstacle: .itemsAreMissing))

        #expect(rename(DiskFileSystem.filePath(x), DiskFileSystem.filePath(try root.appending("old"))) == 0)
        #expect(await look(x, number) == UndoFinding(missing: [x], gone: [x], obstacle: .itemsAreMissing))
        #expect(await look(x, elsewhere) == UndoFinding(missing: [x], obstacle: .itemsAreMissing))
        try await disk.writeFile(x, Data())
        #expect(await look(x, number) == UndoFinding(missing: [x], gone: [x], obstacle: .itemsAreMissing))

        // Without the folder it can come back.
        #expect(
            rename(DiskFileSystem.filePath(folder), DiskFileSystem.filePath(try root.appending("away"))) == 0)
        #expect(await look(x, number) == UndoFinding(missing: [x], obstacle: .itemsAreMissing))
    }
}
