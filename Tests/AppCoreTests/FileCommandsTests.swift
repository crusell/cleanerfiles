import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window with /left and /right, built as the app builds it, whose watchers report nothing, and the engine of the app
/// without a process.
@MainActor
private final class Journey {
    /// `AppEngine` is made before the windows, which need its queue.
    private final class Holder {
        var windows: MainWindows?
    }

    let double = JobEngineDouble()
    let files: InMemoryFileSystem
    let engine: AppEngine
    let window: MainWindow
    private let holder = Holder()
    private let updates = AsyncStream.makeStream(of: EngineUpdate.self)
    private var jobs: [JobID: Job] = [:]
    /// What the engine says a job has done, for one that does not go the plain way.
    var items: [JobID: [JobItem]] = [:]
    private var revision: UInt64 = 0

    var model: WindowModel { window.model }
    var commands: FileCommandsModel { model.fileCommands }
    var left: TabModel { model.panes.first.currentTab }
    var right: TabModel { model.panes.second.currentTab }

    /// `names` are in /left; those that end with a slash are folders. `listed` is asked instead of the files.
    init(
        _ names: [String] = ["a", "b", "folder/", ".hidden"], caseSensitive: Bool = false, trash: Bool = true,
        readOnly: Bool = false, listed: ((InMemoryFileSystem) -> any FileSystem)? = nil
    ) async throws {
        let filling = InMemoryFileSystem(id: .local)
        for folder in ["left", "right"] { try await filling.createDirectory(path(folder)) }
        for name in names {
            if name.hasSuffix("/") {
                try await filling.createDirectory(path("left", String(name.dropLast())))
            } else {
                try await filling.writeFile(path("left", name), Data())
            }
        }
        var capabilities = Capabilities.inMemoryDefault
        capabilities.caseSensitive = caseSensitive
        capabilities.trash = trash
        capabilities.readOnly = readOnly
        files = filling.view(capabilities: capabilities)
        engine = AppEngine(
            jobs: double.engine, updates: updates.stream, listings: { [holder] in holder.windows?.openListings ?? [] },
            directoriesChanged: { [holder] in holder.windows?.directoriesChanged($0) })
        let windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: testServices(listed?(files) ?? files), transfers: engine.transfers, prompts: engine.prompts,
            conflicts: engine.conflicts
        ) { _ in }
        holder.windows = windows
        window = windows.window(UUID())
        commands.isOneVolume = { _, _ in true }
        engine.start()
        try await double.next(.listJobs).reply(.jobs([]))
        try await until {
            left.listing.state == .loaded && right.listing.state == .loaded && left.capabilities != nil
                && right.capabilities != nil
        }
        try await double.settle()
    }

    func select(_ names: String...) { left.selection = Selection(names: Set(names.map(name))) }

    /// What has been submitted so far.
    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// Answers the next submit, and then the question for the queue, in which the job runs.
    @discardableResult func accept() async throws -> JobID {
        let call = try await double.nextSubmit()
        guard case .submit(let spec) = call.request else { throw NotMet() }
        let id = UUID()
        jobs[id] = transferJob(id, .running, spec.operation)
        call.reply(.jobID(id))
        try await double.next(.listJobs).reply(.jobs(Array(jobs.values)))
        try await until { engine.transfers.job(id) != nil }
        return id
    }

    /// The engine tells of the end of the job. The folders are those that it has changed.
    func finish(_ id: JobID, _ state: JobState = .completed, _ error: VFSError? = nil, in folders: [Location]? = nil)
        throws
    {
        revision += 1
        // The names of what a job has made or renamed are asked for once it has succeeded.
        switch jobs[id]?.spec.operation {
        case .makeDirectory, .createFile, .renameBatch:
            if state == .completed {
                let page = JobItemPage(items: items[id] ?? [], hasMore: false)
                _ = Task { try await double.next(.jobItems(id, page: 0)).reply(.jobItems(page)) }
            }
        default: break
        }
        jobs[id] = nil
        let summary = JobSummary(
            warned: 0, frequentErrors: error.map { [JobSummary.ErrorCount(error: $0, count: 1)] } ?? [], warnings: [])
        updates.continuation.yield(
            .event(
                .jobStateChanged(
                    JobStateChange(
                        jobID: id, state: state, pauseReason: nil, counters: transferCounters(),
                        changedDirectories: try folders ?? [location("left")], summary: summary, revision: revision))))
    }

    func confirmed() throws {
        let prompt = try #require(commands.prompt)
        commands.confirm(prompt.id)
    }

    /// Nothing more comes, and the engine was asked for this many jobs.
    func expectSubmits(_ count: Int, _ comment: Comment? = nil) async throws {
        try await double.settle()
        #expect(specs.count == count, comment)
    }
}

private func sources(_ names: String...) throws -> [SourceRef] {
    try names.map { SourceRef(location: try location("left", $0)) }
}

private func refused(trashOf name: String, _ error: VFSError, _ id: JobItemID, of job: JobID) throws -> JobItem {
    JobItem(
        id: id, jobID: job, kind: .file, action: .trash, source: try location("left", name), destination: nil, size: 0,
        bytesDone: 0, state: .failed, lastError: error, conflict: nil, resultPath: nil, resultSnapshot: nil,
        wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil)
}

private let noTrash = VFSError.unsupported(operation: "trash")

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_FileCommands {
    private nonisolated static let all: [(command: Command, failure: FileCommandFailure)] = [
        (.copyToOtherPane, .copy), (.moveToOtherPane, .move), (.duplicate, .duplicate), (.newFolder, .newFolder),
        (.newFile, .newFile), (.trashOrDelete, .trash), (.deleteImmediately, .delete), (.rename, .rename),
    ]

    /// Runs the command up to its submit.
    private func run(_ command: Command, in journey: Journey) throws {
        journey.model.perform(command)
        if command == .rename { journey.commands.commitRename("new name") }
        if command == .deleteImmediately { try journey.confirmed() }
    }

    // MARK: - One job each

    @Test("Each command submits exactly one job", arguments: all.map(\.command))
    func oneJob(_ command: Command) async throws {
        let journey = try await Journey()
        journey.select("a")
        try run(command, in: journey)
        try await until { !journey.specs.isEmpty }
        try await journey.expectSubmits(1)
        let here = try location("left")
        let item = try location("left", "a")
        let expected: (JobSpec.Operation, ConflictPolicy) =
            switch command {
            case .copyToOtherPane: (.copy(sources: try sources("a"), destinationDirectory: try location("right")), .ask)
            case .moveToOtherPane: (.move(sources: try sources("a"), destinationDirectory: try location("right")), .ask)
            case .duplicate: (.copy(sources: try sources("a"), destinationDirectory: here), .keepBoth)
            case .newFolder: (.makeDirectory(at: try location("left", "untitled folder")), .keepBoth)
            case .newFile: (.createFile(at: try location("left", "untitled file")), .keepBoth)
            case .trashOrDelete: (.trash(targets: [item]), .ask)
            case .deleteImmediately: (.delete(targets: [item]), .ask)
            case .rename:
                (.renameBatch(directory: here, renames: [RenamePair(from: name("a"), to: name("new name"))]), .ask)
            default: throw NotMet()
            }
        #expect(journey.specs == [JobSpec(operation: expected.0, conflictPolicy: expected.1)])
        #expect(journey.commands.prompt == nil)
    }

    @Test("Several items go into one job, in the order of the list, without those that are hidden or gone")
    func severalItems() async throws {
        let journey = try await Journey()
        journey.select("b", "a", ".hidden", "gone")
        journey.model.perform(.trashOrDelete)
        try await until { !journey.specs.isEmpty }
        let targets = [try location("left", "a"), try location("left", "b")]
        #expect(journey.specs.map(\.operation) == [.trash(targets: targets)])
    }

    @Test("The row .. is never a source")
    func parentRow() async throws {
        let journey = try await Journey()
        journey.model.settings.showsParentFolderRow = true
        journey.left.goToParentRow()
        #expect(journey.model.isAtParentRow(journey.left))
        for (command, _) in Self.all where command != .newFolder && command != .newFile {
            #expect(journey.model.state(of: command) == .disabled(.nothingSelected), "\(command)")
            journey.model.perform(command)
        }
        #expect(journey.commands.prompt == nil && journey.commands.rename == nil)
        try await journey.expectSubmits(0)
    }

    // MARK: - State

    @Test("On a read-only file system every command says so, and does nothing")
    func readOnly() async throws {
        let journey = try await Journey(readOnly: true)
        journey.select("a")
        for (command, _) in Self.all {
            #expect(journey.model.state(of: command) == .disabled(.readOnly), "\(command)")
            journey.model.perform(command)
        }
        #expect(journey.commands.prompt == nil && journey.commands.rename == nil)
        try await journey.expectSubmits(0)
    }

    @Test("Rename wants one item, and while a name is edited no other command starts")
    func states() async throws {
        let journey = try await Journey()
        #expect(journey.model.state(of: .rename) == .disabled(.nothingSelected))
        #expect(journey.model.state(of: .newFolder) == .enabled)
        journey.select("a", "b")
        #expect(journey.model.state(of: .rename) == .disabled(.severalSelected))
        #expect(journey.model.state(of: .duplicate) == .enabled)
        journey.select("a")
        journey.model.perform(.rename)
        for (command, _) in Self.all {
            #expect(journey.model.state(of: command) == .disabled(.nameIsBeingEdited), "\(command)")
        }
        journey.commands.cancelRename()
        for (command, _) in Self.all { #expect(journey.model.state(of: command) == .enabled, "\(command)") }
        try await journey.expectSubmits(0)
    }

    @Test("Results of a search have no folder for a new item, and can be put into the Trash")
    func results() async throws {
        let journey = try await Journey()
        journey.left.search(for: "a")
        for command in [Command.newFolder, .newFile, .rename, .duplicate] {
            #expect(journey.model.state(of: command) == .disabled(.resultsAreShown), "\(command)")
        }
        journey.left.selection.select(name("/x/a"))
        #expect(journey.model.state(of: .trashOrDelete) == .enabled)
    }

    @Test("Before the capabilities are known no command is unavailable, and without a queue all are")
    func availability() throws {
        func window(_ transfers: TransferQueueModel?) throws -> WindowModel {
            let window = WindowModel(
                first: PaneModel(tab: TabModel(location: try location("a"))),
                second: PaneModel(tab: TabModel(location: try location("b"))), transfers: transfers)
            window.panes.first.currentTab.selection.select(name("x"))
            return window
        }
        let queue = TransferQueueModel(engine: JobEngineDouble().engine)
        for (command, _) in Self.all {
            #expect(try window(queue).state(of: command) == .enabled, "\(command)")
            #expect(try window(nil).state(of: command) == .disabled(.notAvailableYet), "\(command)")
        }
    }

    // MARK: - Delete

    @Test("Where there is no Trash, a delete is submitted only after the confirmation")
    func permanent() async throws {
        let journey = try await Journey(trash: false)
        journey.select("a", "b")
        journey.model.perform(.trashOrDelete)
        #expect(journey.commands.prompt?.kind == .confirmDelete(names: ["a", "b"], reason: .permanent))
        try await journey.expectSubmits(0)
        try journey.confirmed()
        try await until { !journey.specs.isEmpty }
        let targets = [try location("left", "a"), try location("left", "b")]
        #expect(journey.specs == [JobSpec(operation: .delete(targets: targets), conflictPolicy: .ask)])
    }

    @Test("Unknown capabilities give trash, never delete, and so do results, which can be on another volume")
    func unknownTrash() async throws {
        let journey = try await Journey(trash: false)
        journey.left.capabilities = nil
        journey.select("a")
        journey.model.perform(.trashOrDelete)
        try await until { !journey.specs.isEmpty }
        #expect(journey.specs.map(\.operation) == [.trash(targets: [try location("left", "a")])])
        #expect(journey.commands.prompt == nil)

        let other = try await Journey(trash: false)
        other.left.search(for: "a")
        let found = Entry(name: name("a"), kind: .file, isHidden: false, backendSpecific: [:])
        let changes = other.left.listing.changes
        other.left.listing.list(from: {
            AsyncThrowingStream {
                $0.yield([found.result(at: try! path("elsewhere", "a"))])
                $0.finish()
            }
        })
        try await shownNames(changes) { $0.state == .loaded }
        other.left.selection.selectAll(in: other.left.listing.rows.orderedNames)
        other.model.perform(.trashOrDelete)
        try await until { !other.specs.isEmpty }
        #expect(other.specs.map(\.operation) == [.trash(targets: [try location("elsewhere", "a")])])
    }

    @Test("A confirmation deletes the items that it was opened for, once")
    func fixedItems() async throws {
        let journey = try await Journey()
        journey.select("a")
        journey.model.perform(.deleteImmediately)
        let prompt = try #require(journey.commands.prompt)
        #expect(prompt.kind == .confirmDelete(names: ["a"], reason: .immediately))
        journey.select("b", "folder")
        journey.left.navigate(to: try location("right"))
        journey.commands.confirm(UUID())
        #expect(journey.commands.prompt == prompt)
        journey.commands.confirm(prompt.id)
        journey.commands.confirm(prompt.id)
        #expect(journey.commands.prompt == nil)
        try await until { !journey.specs.isEmpty }
        try await journey.expectSubmits(1)
        #expect(journey.specs.first?.operation == .delete(targets: [try location("left", "a")]))
    }

    @Test("A dismissed confirmation deletes nothing, and the next prompt shows then")
    func dismissed() async throws {
        let journey = try await Journey()
        journey.select("a")
        journey.model.perform(.deleteImmediately)
        journey.select("b")
        journey.model.perform(.deleteImmediately)
        let first = try #require(journey.commands.prompt)
        journey.commands.dismiss(first.id)
        let second = try #require(journey.commands.prompt)
        #expect(second.kind == .confirmDelete(names: ["b"], reason: .immediately))
        journey.commands.confirm(first.id)
        #expect(journey.commands.prompt == second)
        journey.commands.dismiss(second.id)
        #expect(journey.commands.prompt == nil)
        try await journey.expectSubmits(0)
    }

    @Test("Items that the volume cannot put into its Trash are asked about, those of every page and no others")
    func notTrashed() async throws {
        let journey = try await Journey(["a", "b", "c"])
        journey.select("a", "b", "c")
        journey.model.perform(.trashOrDelete)
        let job = try await journey.accept()
        try journey.finish(job, .completedWithErrors, .permissionDenied(path("left", "b")))
        let denied = VFSError.permissionDenied(try path("left", "b"))
        try await journey.double.next(.jobItems(job, page: 0)).reply(
            .jobItems(
                JobItemPage(
                    items: [
                        try refused(trashOf: "a", noTrash, 1, of: job), try refused(trashOf: "b", denied, 2, of: job),
                    ], hasMore: true)))
        #expect(journey.commands.prompt == nil)
        try await journey.double.next(.jobItems(job, page: 1)).reply(
            .jobItems(JobItemPage(items: [try refused(trashOf: "c", noTrash, 3, of: job)], hasMore: false)))
        try await until { journey.commands.prompt != nil }
        #expect(journey.commands.prompt?.kind == .confirmDelete(names: ["a", "c"], reason: .notTrashed))
        #expect(journey.engine.transfers.items(of: job) == nil, "The panel has not opened the row")
        journey.select("b")
        try await journey.expectSubmits(1)
        try journey.confirmed()
        try await until { journey.specs.count == 2 }
        #expect(
            journey.specs.last
                == JobSpec(
                    operation: .delete(targets: [try location("left", "a"), try location("left", "c")]),
                    conflictPolicy: .ask))
    }

    @Test("A trash job that failed for another reason asks nothing, nor does one that succeeded")
    func otherTrashFailure() async throws {
        let journey = try await Journey()
        journey.select("a")
        journey.model.perform(.trashOrDelete)
        let job = try await journey.accept()
        let denied = VFSError.permissionDenied(try path("left", "a"))
        try journey.finish(job, .failed, denied)
        try await journey.double.next(.jobItems(job, page: 0)).reply(
            .jobItems(JobItemPage(items: [try refused(trashOf: "a", denied, 1, of: job)], hasMore: false)))
        journey.model.perform(.trashOrDelete)
        try journey.finish(try await journey.accept())
        try await journey.expectSubmits(2)
        #expect(journey.commands.prompt == nil)
        #expect(!journey.double.requests.dropLast().contains(.jobItems(job, page: 1)))
    }

    // MARK: - Move

    @Test("A move between two volumes is not submitted, and says why")
    func twoVolumes() async throws {
        let journey = try await Journey()
        journey.commands.isOneVolume = { _, _ in false }
        journey.select("a")
        journey.model.perform(.moveToOtherPane)
        try await until { journey.commands.prompt != nil }
        #expect(journey.commands.prompt?.kind == .moveNeedsOneVolume)
        try journey.confirmed()
        #expect(journey.commands.prompt != nil, "There is nothing to confirm")
        try await journey.expectSubmits(0)
    }

    @Test("A move has the items and the folder of its start, whatever is selected while the volumes are compared")
    func moveItems() async throws {
        let journey = try await Journey()
        let asked = Recorder<[VFSPath]>()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        journey.commands.isOneVolume = { items, folder in
            asked.append(items + [folder])
            for await _ in gate { break }
            return true
        }
        journey.select("a", "b")
        journey.model.perform(.moveToOtherPane)
        try await until { !asked.values.isEmpty }
        journey.select("folder")
        journey.right.navigate(to: try location("left", "folder"))
        open.yield()
        try await until { !journey.specs.isEmpty }
        #expect(asked.values == [[try path("left", "a"), try path("left", "b"), try path("right")]])
        #expect(
            journey.specs.map(\.operation) == [
                .move(sources: try sources("a", "b"), destinationDirectory: try location("right"))
            ])
    }

    @Test("Items in one temporary folder are on one volume, and what is missing is on none")
    func volumes() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: scratch.appending(path: "to"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try Data().write(to: scratch.appending(path: "å file"))
        // The link itself is the item, wherever it leads.
        try FileManager.default.createSymbolicLink(
            atPath: scratch.appending(path: "link").path, withDestinationPath: "/dev/null")
        let folder = try DiskFileSystem.path(scratch.path)
        let items = try ["å file", "link"].map { try folder.appending($0) }
        let isOneVolume = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b")))
        ).fileCommands.isOneVolume
        #expect(await isOneVolume(items, try folder.appending("to")))
        #expect(await !isOneVolume(items, try folder.appending("missing")))
        #expect(await !isOneVolume(items + [try folder.appending("missing")], try folder.appending("to")))
        #expect(await !isOneVolume(items, try path("dev")), "The devices are a file system of their own")
    }

    // MARK: - Rename

    /// An editor for `a`.
    private func editing(
        _ names: [String] = ["a", "b", "folder/", ".hidden"], caseSensitive: Bool = false
    ) async throws -> Journey {
        let journey = try await Journey(names, caseSensitive: caseSensitive)
        journey.left.selection.select(name(names[0]))
        journey.model.perform(.rename)
        let edit = try #require(journey.commands.rename)
        #expect(edit.name == name(names[0]) && !edit.isFolder)
        #expect(edit.folder == (try location("left")))
        #expect(edit.tab == ObjectIdentifier(journey.left) && edit.visit == journey.left.visit)
        return journey
    }

    private func renamed(_ old: String, _ new: String) throws -> [JobSpec.Operation] {
        [.renameBatch(directory: try location("left"), renames: [RenamePair(from: name(old), to: name(new))])]
    }

    @Test(
        "A name that cannot be keeps the editor open with the reason, and the next one can be good",
        arguments: [
            ("", RenameProblem.empty), ("x/y", .hasSlash), ("x\0y", .hasNull), ("b", .exists), ("B", .exists),
            (".HIDDEN", .exists), ("folder", .exists), ("..", .notAllowed),
        ])
    func refusedNames(text: String, problem: RenameProblem) async throws {
        let journey = try await editing()
        let edit = try #require(journey.commands.rename)
        journey.commands.commitRename(text)
        try await until { journey.commands.rename?.problem != nil }
        #expect(journey.commands.rename?.problem == problem)
        #expect(journey.commands.rename?.id == edit.id)
        try await journey.expectSubmits(0)
        journey.commands.commitRename("good")
        try await until { !journey.specs.isEmpty }
        #expect(journey.specs.map(\.operation) == (try renamed("a", "good")))
        #expect(journey.commands.rename == nil)
        #expect(journey.commands.prompt == nil)
    }

    @Test("An item that Filter in Pane leaves out still has its name")
    func filteredName() async throws {
        let journey = try await Journey()
        let changes = journey.left.listing.changes
        journey.left.filter = "a"
        try await shownNames(changes) { $0.rows.names == ["a"] }
        journey.select("a")
        journey.model.perform(.rename)
        journey.commands.commitRename("b")
        #expect(journey.commands.rename?.problem == .exists)
        try await journey.expectSubmits(0)
    }

    @Test("The case of a name can change, and where case counts another item can have the name in other case")
    func changedCase() async throws {
        let ignoring = try await editing()
        ignoring.commands.commitRename("A")
        try await until { !ignoring.specs.isEmpty }
        #expect(ignoring.specs.map(\.operation) == (try renamed("a", "A")))

        let sensitive = try await editing(caseSensitive: true)
        sensitive.commands.commitRename("B")
        try await until { !sensitive.specs.isEmpty }
        #expect(sensitive.specs.map(\.operation) == (try renamed("a", "B")))

        let unknown = try await editing(caseSensitive: true)
        unknown.left.capabilities = nil
        unknown.commands.commitRename("B")
        #expect(unknown.commands.rename?.problem == .exists)
    }

    @Test("A name that differs only in its Unicode form exists, also where case counts", arguments: [true, false])
    func unicodeForm(caseSensitive: Bool) async throws {
        let journey = try await editing(["a", "e\u{301}"], caseSensitive: caseSensitive)
        journey.commands.commitRename("\u{E9}")
        #expect(journey.commands.rename?.problem == .exists)
        if !caseSensitive {
            journey.commands.commitRename("\u{C9}")
            #expect(journey.commands.rename?.problem == .exists)
        }
        try await journey.expectSubmits(0)
    }

    @Test("The same name, and Esc, close the editor without a job")
    func unchanged() async throws {
        let journey = try await editing()
        journey.commands.commitRename("a")
        #expect(journey.commands.rename == nil)
        journey.model.perform(.rename)
        journey.commands.cancelRename()
        #expect(journey.commands.rename == nil)
        journey.model.perform(.rename)
        journey.commands.commitRename("c")
        journey.commands.cancelRename()
        try await journey.expectSubmits(0, "Esc while the name is made")
    }

    @Test("A second Return while the name is made does nothing")
    func twoCommits() async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        journey.commands.commitRename("d")
        try await until { !journey.specs.isEmpty }
        try await journey.expectSubmits(1)
        #expect(journey.specs.map(\.operation) == (try renamed("a", "c")))
    }

    @Test("A refresh, another order and another selection leave the editor at its item")
    func editorStays() async throws {
        let journey = try await editing()
        let edit = try #require(journey.commands.rename)
        try await journey.files.writeFile(path("left", "0"), Data())
        journey.left.listing.reload()
        try await until { journey.left.listing.rows.names.first == "folder" && journey.left.listing.order.count == 4 }
        journey.left.sort = SortDescriptor(key: .name, ascending: false)
        try await until { journey.left.listing.rows.names == ["folder", "b", "a", "0"] }
        journey.select("b")
        try await journey.double.settle()
        #expect(journey.commands.rename == edit)
        journey.commands.commitRename("c")
        try await until { !journey.specs.isEmpty }
        #expect(journey.specs.map(\.operation) == (try renamed("a", "c")))
    }

    enum End: CaseIterable { case navigation, sameFolder, closedTab, lostItem }

    @Test("The editor ends without a job when its item or its folder no longer shows", arguments: End.allCases)
    func editorEnds(_ end: End) async throws {
        let journey = try await Journey()
        if end == .closedTab {
            journey.model.perform(.newTab)
            try await until { journey.left.listing.state == .loaded }
        }
        journey.select("a")
        journey.model.perform(.rename)
        #expect(journey.commands.rename != nil)
        switch end {
        case .navigation: journey.left.navigate(to: try location("right"))
        case .sameFolder: journey.left.navigate(to: try location("left"))
        case .closedTab: journey.model.perform(.closeTab)
        case .lostItem:
            try await journey.files.remove(path("left", "a"))
            journey.left.listing.reload()
        }
        // What the view commits as it goes.
        if end != .lostItem { journey.commands.commitRename("c") }
        try await until { journey.commands.rename == nil }
        try await journey.expectSubmits(0)
    }

    @Test("A name that was committed by the click that leaves the folder is still given")
    func committedBeforeNavigation() async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        journey.left.navigate(to: try location("right"))
        try await until { !journey.specs.isEmpty }
        #expect(journey.specs.map(\.operation) == (try renamed("a", "c")))
    }

    @Test("The row is busy until the job ends, and then the selection follows the new name")
    func afterRename() async throws {
        let journey = try await editing()
        let folder = try location("left")
        journey.commands.commitRename("c")
        try await until { journey.commands.isRenaming(name("a"), in: folder) }
        let job = try await journey.accept()
        #expect(journey.commands.isRenaming(name("a"), in: folder))
        #expect(!journey.commands.isRenaming(name("b"), in: folder))
        #expect(!journey.commands.isRenaming(name("a"), in: try location("right")))
        try await journey.files.rename(path("left", "a"), to: path("left", "c"), overwrite: false)
        try journey.finish(job)
        try await until { journey.left.selection.names == [name("c")] }
        #expect(!journey.commands.isRenaming(name("a"), in: folder))
        #expect(journey.commands.rename == nil)
    }

    @Test("The selection does not follow when the user has selected something else")
    func otherSelection() async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        let job = try await journey.accept()
        journey.select("b")
        try await journey.files.rename(path("left", "a"), to: path("left", "c"), overwrite: false)
        try journey.finish(job)
        try await until { journey.left.listing.rows.indexByName[name("c")] != nil }
        try await journey.double.settle()
        #expect(journey.left.selection.names == [name("b")])
    }

    // MARK: - New items

    @Test("A new item gets the first free number, also beside hidden items and names in other case")
    func freeName() async throws {
        let journey = try await Journey([
            "UNTITLED folder/", "untitled folder 2", "untitled folder 4", "untitled folderx", "untitled file",
        ])
        journey.model.perform(.newFolder)
        journey.model.perform(.newFile)
        try await until { journey.specs.count == 2 }
        #expect(
            Set(journey.specs.map { "\($0.operation)" }) == [
                "\(JobSpec.Operation.makeDirectory(at: try location("left", "untitled folder 3")))",
                "\(JobSpec.Operation.createFile(at: try location("left", "untitled file 2")))",
            ])

        let hidden = try await Journey([".new"])
        hidden.commands.names = NewItemNames(folder: ".new", file: ".new")
        hidden.model.perform(.newFolder)
        try await until { !hidden.specs.isEmpty }
        #expect(hidden.specs.map(\.operation) == [.makeDirectory(at: try location("left", ".new 2"))])
        hidden.model.perform(.newFolder)
        try await until { hidden.specs.count == 2 }
        #expect(
            hidden.specs.last?.operation == .makeDirectory(at: try location("left", ".new 3")),
            "The first one is still being made")
    }

    @Test("A new folder is selected and renamed once it is made and listed, a new file only selected")
    func afterNewItem() async throws {
        let journey = try await Journey()
        journey.select("a")
        journey.model.perform(.newFolder)
        let folder = try await journey.accept()
        try await journey.files.createDirectory(path("left", "untitled folder"))
        journey.left.listing.reload()
        try await until { journey.left.listing.rows.indexByName[name("untitled folder")] != nil }
        try await journey.double.settle()
        #expect(journey.left.selection.names == [name("a")], "The job has not ended")
        #expect(journey.commands.rename == nil)
        try journey.finish(folder, in: [])
        try await until { journey.commands.rename != nil }
        #expect(journey.commands.rename?.name == name("untitled folder") && journey.commands.rename?.isFolder == true)
        #expect(journey.left.selection.names == [name("untitled folder")])

        journey.commands.cancelRename()
        journey.model.perform(.newFile)
        let file = try await journey.accept()
        try journey.finish(file, in: [])
        try await journey.double.settle()
        #expect(journey.left.selection.names == [name("untitled folder")], "The file is not listed")
        try await journey.files.writeFile(path("left", "untitled file"), Data())
        journey.left.listing.reload()
        try await until { journey.left.selection.names == [name("untitled file")] }
        #expect(journey.commands.rename == nil)
    }

    enum Elsewhere: CaseIterable { case otherFolder, backAgain, otherPane, otherEdit }

    @Test("No rename opens for a new folder when the user is elsewhere by then", arguments: Elsewhere.allCases)
    func newFolderElsewhere(_ place: Elsewhere) async throws {
        let journey = try await Journey()
        journey.model.perform(.newFolder)
        let job = try await journey.accept()
        switch place {
        case .otherFolder: journey.left.navigate(to: try location("right"))
        case .backAgain:
            journey.left.navigate(to: try location("right"))
            journey.left.goBack()
        case .otherPane: journey.model.perform(.switchPane)
        case .otherEdit:
            journey.select("a")
            journey.model.perform(.rename)
        }
        let edit = journey.commands.rename
        try await journey.files.createDirectory(path("left", "untitled folder"))
        try journey.finish(job)
        if place != .otherFolder {
            try await until { journey.left.listing.rows.indexByName[name("untitled folder")] != nil }
        }
        try await journey.double.settle()
        #expect(journey.commands.rename == edit)
        let isSelected = journey.left.selection.names == [name("untitled folder")]
        #expect(isSelected == (place == .otherPane || place == .otherEdit))
    }

    @Test("Where Keep Both has chosen another name, that item is selected and renamed, not the one with the name")
    func keptBoth() async throws {
        let journey = try await Journey()
        journey.model.perform(.newFolder)
        let job = try await journey.accept()
        // Another program has taken the name since the folder was listed.
        try await journey.files.createDirectory(path("left", "untitled folder"))
        try await journey.files.createDirectory(path("left", "untitled folder 2"))
        journey.items[job] = [
            JobItem(
                id: 1, jobID: job, kind: .directory, action: .makeDirectory, source: nil,
                destination: try location("left", "untitled folder"), size: 0, bytesDone: 0, state: .done,
                lastError: nil, conflict: nil, resultPath: try path("left", "untitled folder 2"), resultSnapshot: nil,
                wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil)
        ]
        try journey.finish(job)
        try await until { journey.commands.rename != nil }
        #expect(journey.commands.rename?.name == name("untitled folder 2"))
        #expect(journey.left.selection.names == [name("untitled folder 2")])
    }

    // MARK: - Failures

    @Test("A submit that fails gives a prompt and opens the transfer panel", arguments: all.map(\.command))
    func failedSubmit(_ command: Command) async throws {
        let failure = try #require(Self.all.first { $0.command == command }?.failure)
        let journey = try await Journey()
        journey.select("a")
        try run(command, in: journey)
        try await journey.double.nextSubmit().fail(.timedOut)
        try await until { journey.commands.prompt != nil }
        let prompt = try #require(journey.commands.prompt)
        #expect(prompt.kind == .failed(failure, .timedOut))
        #expect(journey.model.bottomPanel.tab == .transfers)
        #expect(!journey.commands.isRenaming(name("a"), in: try location("left")))
        journey.commands.confirm(prompt.id)
        #expect(journey.commands.prompt == prompt, "There is nothing to confirm")
        journey.commands.dismiss(prompt.id)
        #expect(journey.commands.prompt == nil)
        try await journey.expectSubmits(1)
    }

    @Test("A cancelled submit is no failure", arguments: all.map(\.command))
    func cancelledSubmit(_ command: Command) async throws {
        let journey = try await Journey()
        journey.select("a")
        try run(command, in: journey)
        try await journey.double.nextSubmit().fail(.cancelled)
        try await until { journey.model.bottomPanel.tab == .transfers }
        #expect(journey.commands.prompt == nil)
    }

    @Test("Of the jobs that fail, those without a place of their own give a prompt", arguments: all.map(\.command))
    func failedJob(_ command: Command) async throws {
        let failure = try #require(Self.all.first { $0.command == command }?.failure)
        let journey = try await Journey()
        journey.select("a")
        try run(command, in: journey)
        let error = VFSError.alreadyExists(try path("left", "x"))
        try journey.finish(try await journey.accept(), .failed, error)
        try await journey.double.settle()
        let hasPrompt = [.rename, .newFolder, .newFile].contains(failure)
        #expect(journey.commands.prompt?.kind == (hasPrompt ? .failed(failure, error) : nil))
        #expect(!journey.commands.isRenaming(name("a"), in: try location("left")))
        #expect(journey.commands.rename == nil)
        #expect(journey.left.selection.names == [name("a")])
    }

    @Test("A cancelled job gives no prompt, and its row is no longer busy")
    func cancelledJob() async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        try journey.finish(try await journey.accept(), .cancelled)
        try await until { !journey.commands.isRenaming(name("a"), in: try! location("left")) }
        #expect(journey.commands.prompt == nil)
    }

    @Test("A job that ends before the answer to its submit, or whose row is removed, is followed to its end")
    func earlyEnd() async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        let call = try await journey.double.nextSubmit()
        let id = UUID()
        try journey.finish(id, .failed, .readOnly)
        let ended = transferJob(id, .failed, revision: 0)
        try await journey.double.next(.listJobs).reply(.jobs([ended]))
        try await until { journey.engine.transfers.job(id) != nil }
        call.reply(.jobID(id))
        try await until { journey.commands.prompt != nil }
        #expect(journey.commands.prompt?.kind == .failed(.rename, .readOnly))

        journey.model.perform(.rename)
        journey.commands.commitRename("d")
        _ = try await journey.accept()
        #expect(journey.commands.isRenaming(name("a"), in: try location("left")))
        async let loaded: Void = journey.engine.transfers.load()
        try await journey.double.next(.listJobs).reply(.jobs([]))
        await loaded
        #expect(!journey.commands.isRenaming(name("a"), in: try location("left")))
    }

    @Test("A row does not stay busy for a job that gets no row", arguments: [true, false])
    func noRow(isRead: Bool) async throws {
        let journey = try await editing()
        journey.commands.commitRename("c")
        let call = try await journey.double.nextSubmit()
        let id = UUID()
        if isRead {
            // Ended and removed before the answer to the submit.
            try journey.finish(id)
            try await journey.double.next(.listJobs).reply(.jobs([]))
            try await journey.double.settle()
        }
        #expect(journey.commands.isRenaming(name("a"), in: try location("left")))
        call.reply(.jobID(id))
        if !isRead { try await journey.double.next(.listJobs).fail(.timedOut) }
        try await until { !journey.commands.isRenaming(name("a"), in: try! location("left")) }
        #expect(journey.commands.prompt == nil)
        try await journey.expectSubmits(1)
    }

    // MARK: - The panes after a job

    /// The production path: the event of the engine reaches the panes through `AppEngine` and `MainWindows`.
    @Test("After each job the panes that show its folders list them again", arguments: all.map(\.command))
    func refresh(_ command: Command) async throws {
        var listing: ListingFileSystem?
        let journey = try await Journey(listed: { files in
            let listed = ListingFileSystem(files)
            for list in 1...12 { listed.release(3, ofList: list) }
            listing = listed
            return listed
        })
        let listed = try #require(listing)
        #expect(listed.listCount == 2)
        journey.select("a")
        try run(command, in: journey)
        let job = try await journey.accept()

        let (files, a) = (journey.files, try path("left", "a"))
        var folders = [try location("left")]
        switch command {
        case .copyToOtherPane:
            try await files.writeFile(path("right", "a"), Data())
            folders = [try location("right")]
        case .moveToOtherPane:
            try await files.rename(a, to: path("right", "a"), overwrite: false)
            folders.append(try location("right"))
        case .duplicate: try await files.writeFile(path("left", "a 2"), Data())
        case .newFolder: try await files.createDirectory(path("left", "untitled folder"))
        case .newFile: try await files.writeFile(path("left", "untitled file"), Data())
        case .rename: try await files.rename(a, to: path("left", "new name"), overwrite: false)
        default: try await files.remove(a)
        }
        try await journey.double.settle()
        #expect(listed.listCount == 2, "Nothing but the event of the job makes the panes list")

        try journey.finish(job, in: folders)
        let expected: (left: [String], right: [String]) =
            switch command {
            case .copyToOtherPane: (["folder", "a", "b"], ["a"])
            case .moveToOtherPane: (["folder", "b"], ["a"])
            case .duplicate: (["folder", "a", "a 2", "b"], [])
            case .newFolder: (["folder", "untitled folder", "a", "b"], [])
            case .newFile: (["folder", "a", "b", "untitled file"], [])
            case .rename: (["folder", "b", "new name"], [])
            default: (["folder", "b"], [])
            }
        try await until {
            journey.left.listing.rows.names == expected.left && journey.right.listing.rows.names == expected.right
        }
        try await journey.double.settle()
        #expect(listed.listCount == 2 + folders.count)
    }

    // MARK: - Context menu

    @Test("The context menu has the order of design-spec.md section 9.1")
    func contextMenu() {
        func commands(_ target: MenuBar.ContextTarget) -> [[String]] {
            MenuBar.contextGroups(for: target).map { group in
                group.map { item in
                    switch item {
                    case .command(let command): command.id
                    case .submenu(let id, _): id
                    }
                }
            }
        }
        #expect(
            commands(.items(isLocal: true)) == [
                ["file.open", "file.openWith", "file.quickLook"], ["file.copyToOtherPane", "file.moveToOtherPane"],
                ["file.rename", "file.extractHere", "file.duplicate"], ["edit.copy", "edit.copyPath"],
                ["file.getInfo"], ["file.share"], ["file.trashOrDelete"],
            ])
        let remote = commands(.items(isLocal: false))
        #expect(remote[0] == ["file.open", "file.openWith", "file.editInExternalEditor", "file.quickLook"])
        #expect(remote[3] == ["edit.copy", "edit.copyPath", "edit.copyURL"])
        #expect(
            commands(.emptySpace) == [
                ["file.newFolder", "file.newFile"], ["edit.paste"],
                ["view.asIcons", "view.asList", "view.asColumns", "view.sortBy"], ["server.openTerminalHere"],
            ])
        let sortBy = MenuBar.groups(in: .view).joined().filter {
            if case .submenu("view.sortBy", _) = $0 { true } else { false }
        }
        #expect(MenuBar.contextGroups(for: .emptySpace)[2].last == sortBy.first)
    }

    @Test("Open Context Menu asks whoever shows the window")
    func openContextMenu() async throws {
        let journey = try await Journey()
        let requests = Recorder<Void>()
        journey.model.onOpenContextMenu = { requests.append(()) }
        #expect(journey.model.state(of: .openContextMenu) == .enabled)
        journey.model.perform(.openContextMenu)
        #expect(requests.values.count == 1)
    }
}
