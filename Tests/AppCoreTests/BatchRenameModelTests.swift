import Credentials
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window with /left and /right, built as the app builds it, and the engine of the app without a process.
@MainActor
private final class RenameJourney {
    private final class Holder {
        var windows: MainWindows?
    }

    let double = JobEngineDouble()
    let files: InMemoryFileSystem
    let engine: AppEngine
    let window: MainWindow
    private let holder = Holder()
    private let updates = AsyncStream.makeStream(of: EngineUpdate.self)
    private var revision: UInt64 = 0

    var model: WindowModel { window.model }
    var left: TabModel { model.panes.first.currentTab }

    /// `names` are files in /left.
    init(_ names: [String], caseSensitive: Bool = false) async throws {
        let filling = InMemoryFileSystem(id: .local)
        for folder in ["left", "right"] { try await filling.createDirectory(path(folder)) }
        for name in names { try await filling.writeFile(path("left", name), Data()) }
        var capabilities = Capabilities.inMemoryDefault
        capabilities.caseSensitive = caseSensitive
        files = filling.view(capabilities: capabilities)
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: ConnectionStates(),
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        engine = AppEngine(
            jobs: double.engine, updates: updates.stream, coordinator: coordinator,
            listings: { [holder] in holder.windows?.openListings ?? [] },
            directoriesChanged: { [holder] in holder.windows?.directoriesChanged($0) })
        let windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: testServices(files), transfers: engine.transfers, prompts: engine.prompts,
            conflicts: engine.conflicts
        ) { _ in }
        holder.windows = windows
        window = windows.window(UUID())
        engine.start()
        try await double.next(.listJobs).reply(.jobs([]))
        try await until { left.listing.state == .loaded && left.capabilities != nil }
        try await double.settle()
    }

    func select(_ names: String...) { left.selection = Selection(names: Set(names.map(name))) }

    /// Opens the sheet for the selection, with these rules, and waits for the whole preview.
    func open(_ rules: [RenameRule]) async throws -> BatchRenameModel {
        model.perform(.batchRename)
        let sheet = try #require(model.batchRename)
        sheet.timeZone = TimeZone(identifier: "UTC")!
        sheet.rules = rules
        await sheet.computed()
        return sheet
    }

    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// Answers the next submit, and the question for the queue, in which the job runs.
    func accept() async throws -> JobID {
        let call = try await double.nextSubmit()
        guard case .submit(let spec) = call.request else { throw NotMet() }
        let id = UUID()
        call.reply(.jobID(id))
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running, spec.operation)]))
        try await until { engine.transfers.job(id) != nil }
        return id
    }

    func tell(_ id: JobID, _ state: JobState, failed: Int = 0) throws {
        revision += 1
        var counters = transferCounters()
        counters.itemsFailed = failed
        updates.continuation.yield(
            .event(
                .jobStateChanged(
                    JobStateChange(
                        jobID: id, state: state, pauseReason: nil, counters: counters,
                        changedDirectories: [try location("left")], summary: nil, revision: revision))))
    }

    /// Answers every request for the items of the job until `isDone`: the queue asks for them too.
    func answerItems(
        of id: JobID, _ items: [(String, JobItem.State, VFSError?)], until isDone: () -> Bool
    ) async throws {
        for _ in 0..<3 {
            try await answerItemsOnce(of: id, items)
            try await double.settle()
            if isDone() { return }
        }
        throw NotMet()
    }

    private func answerItemsOnce(of id: JobID, _ items: [(String, JobItem.State, VFSError?)]) async throws {
        let page = JobItemPage(
            items: try items.enumerated().map { index, item in
                let (name, state, error) = item
                return JobItem(
                    id: JobItemID(index + 1), jobID: id, kind: .file, action: .rename,
                    source: try location("left", name),
                    destination: nil, size: 0, bytesDone: 0, state: state, lastError: error, conflict: nil,
                    resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun, warnings: [],
                    previousAttributes: nil)
            }, hasMore: false)
        try await double.next(.jobItems(id, page: 0)).reply(.jobItems(page))
    }
}

@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
@MainActor
struct Unit_App_BatchRenameModel {
    private let number = RenameRule.number(.init(start: 1, digits: 2, position: .replace))

    @Test("Rename Items… needs several selected items")
    func state() async throws {
        let journey = try await RenameJourney(["a", "b"])
        #expect(journey.model.state(of: .batchRename) == .disabled(.nothingSelected))
        journey.select("a")
        #expect(journey.model.state(of: .batchRename) == .disabled(.oneSelected))
        journey.select("a", "b")
        #expect(journey.model.state(of: .batchRename).isEnabled)
    }

    @Test("Numbering follows the pane's current sort order")
    func sortOrder() async throws {
        let journey = try await RenameJourney(["a", "b", "c"])
        journey.left.sort.ascending = false
        try await until { journey.left.listing.rows.names == ["c", "b", "a"] }
        journey.select("a", "b", "c")
        let sheet = try await journey.open([number])
        #expect(sheet.names.map(\.display) == ["c", "b", "a"])
        #expect(sheet.preview.rows.map(\.newName) == ["01", "02", "03"])
    }

    @Test("Apply submits one renameBatch job with every pair whose name changes, from the window, for Undo")
    func apply() async throws {
        let journey = try await RenameJourney(["a.txt", "ab.txt", "b.txt"])
        journey.select("a.txt", "ab.txt", "b.txt")
        let sheet = try await journey.open([.replaceText(.init(find: "a", replacement: "x"))])
        #expect(sheet.canApply)
        sheet.apply()
        let job = try await journey.accept()
        try await journey.double.settle()
        #expect(journey.specs.count == 1)
        let spec = try #require(journey.specs.first)
        #expect(
            spec.operation
                == .renameBatch(
                    directory: try location("left"),
                    renames: [
                        RenamePair(from: name("a.txt"), to: name("x.txt")),
                        RenamePair(from: name("ab.txt"), to: name("xb.txt")),
                    ]))
        #expect(journey.engine.transfers.origin(of: job) == journey.model.id, "Undo works only for the window's jobs")
        #expect(sheet.phase == .renaming(job))
        try journey.tell(job, .completed)
        try await until { journey.model.batchRename == nil }
    }

    @Test("Problems use the file system's rule for case and disable Rename")
    func problems() async throws {
        let upper = RenameRule.changeCase(.init(style: .upper, part: .name))
        let insensitive = try await RenameJourney(["a", "A2", "b"])
        insensitive.select("a", "b")
        let sheet = try await insensitive.open([upper, .addText(.init(text: "2"))])
        #expect(sheet.preview.rows.map(\.problem) == [.existsInFolder, nil] && !sheet.canApply)
        sheet.apply()
        try await insensitive.expectNoSubmit()
        sheet.rules = [.addText(.init(text: "2"))]
        await sheet.computed()
        #expect(sheet.preview.rows.map(\.problem) == [.existsInFolder, nil], "a2 is A2 where case does not count")

        let sensitive = try await RenameJourney(["a", "A2", "b"], caseSensitive: true)
        sensitive.select("a", "b")
        let other = try await sensitive.open([upper, .addText(.init(text: "2"))])
        #expect(other.preview.rows.map(\.problem) == [.existsInFolder, nil], "A2 is taken in both")
        other.rules = [.addText(.init(text: "2"))]
        await other.computed()
        #expect(other.canApply, "a2 is free where case counts")
    }

    @Test("A change in the folder is checked again")
    func folderChanges() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "2"))])
        #expect(sheet.canApply)
        try await journey.files.writeFile(path("left", ".a2"), Data())
        try await journey.files.writeFile(path("left", "a2"), Data())
        journey.left.listing.refresh()
        try await until { sheet.preview.isComplete && sheet.preview.rows.first?.problem == .existsInFolder }
        #expect(!sheet.canApply)
    }

    @Test("Failed rows keep the sheet open, and Retry uses the same job")
    func failure() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "-x"))])
        sheet.apply()
        let job = try await journey.accept()
        try journey.tell(job, .completedWithErrors, failed: 1)
        try await until { sheet.phase == .ended(job) }
        try await journey.answerItems(
            of: job, [("a", .done, nil), ("b", .failed, .permissionDenied(try path("left", "b")))]
        ) { sheet.failedCount == 1 }
        #expect(sheet.phase == .ended(job) && journey.model.batchRename === sheet)
        #expect(sheet.outcomes[name("a")] == .renamed)
        #expect(sheet.outcomes[name("b")] == .failed(.permissionDenied(try path("left", "b"))))
        sheet.retryFailed()
        try await journey.double.next(.retryFailed(job)).reply(.done)
        try await journey.double.settle()
        #expect(journey.specs.count == 1, "No second job")
        #expect(sheet.phase == .ended(job), "A request alone is no sign that the job runs")
        try journey.tell(job, .running)
        try await until { sheet.phase == .renaming(job) }
        #expect(sheet.failedCount == 0 && sheet.outcomes[name("b")] == .waiting)
        try journey.tell(job, .completed)
        try await until { journey.model.batchRename == nil }
    }

    @Test("A stopped job offers no Retry, which the engine would ignore")
    func noRetryAfterStop() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "-x"))])
        sheet.apply()
        let job = try await journey.accept()
        try journey.tell(job, .cancelled, failed: 1)
        try await journey.answerItems(of: job, [("a", .failed, .connectionLost), ("b", .cancelled, nil)]) {
            sheet.failedCount == 1
        }
        #expect(!sheet.canRetry)
        sheet.retryFailed()
        try await journey.double.settle()
        #expect(sheet.phase == .ended(job) && !journey.double.requests.contains(.retryFailed(job)))
    }

    @Test("Cancel closes the sheet also while the job is being submitted")
    func cancelWhileSubmitting() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "-x"))])
        sheet.apply()
        let call = try await journey.double.nextSubmit()
        #expect(sheet.phase == .submitting)
        sheet.close()
        #expect(journey.model.batchRename == nil)
        call.fail(.cancelled)
        try await journey.double.settle()
        #expect(journey.model.batchRename == nil)
    }

    @Test("The reason why a rename did not start goes when a rule changes")
    func submitError() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "-x"))])
        sheet.apply()
        try await journey.double.nextSubmit().fail(.connectionLost)
        try await until { sheet.phase == .editing }
        #expect(sheet.status == .submitFailed(.connectionLost))
        sheet.rules = [.replaceText(.init(find: ".", replacement: "c", isRegularExpression: true))]
        await sheet.computed()
        #expect(sheet.status == .duplicates(2))
    }

    @Test("Stop cancels the job, and the rows follow its items also after the end")
    func stop() async throws {
        let journey = try await RenameJourney(["a", "b"])
        journey.select("a", "b")
        let sheet = try await journey.open([.addText(.init(text: "-x"))])
        sheet.apply()
        let job = try await journey.accept()
        sheet.stop()
        try await journey.double.next(.cancel(job)).reply(.done)
        try journey.tell(job, .cancelled)
        try await journey.answerItems(of: job, [("a", .done, nil), ("b", .cancelled, nil)]) {
            sheet.outcomes[name("a")] == .renamed
        }
        // The clean-up of a cycle gives `a` its old name back.
        try journey.tell(job, .cancelled)
        try await journey.answerItems(of: job, [("a", .cancelled, nil), ("b", .cancelled, nil)]) {
            sheet.outcomes[name("a")] == .cancelled
        }
    }
}

extension RenameJourney {
    fileprivate func expectNoSubmit() async throws {
        try await double.settle()
        #expect(specs.isEmpty)
    }
}
