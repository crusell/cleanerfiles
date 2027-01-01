import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The first pane shows /a with a folder, a file and a hidden file, the second one /b.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_CopyToOtherPane {
    private let engine = JobEngineDouble()
    private let files = InMemoryFileSystem(id: .local)
    private let window: WindowModel
    private var tab: TabModel { window.panes.first.currentTab }

    init() async throws {
        for folder in [["a"], ["a", "folder"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in ["file", ".hidden"] { try await files.writeFile(path("a", file), Data()) }
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b"))),
            transfers: TransferQueueModel(engine: engine.engine))
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
    }

    private var state: CommandState { window.state(of: .copyToOtherPane) }

    @Test("It submits one copy of what is selected and shown to the folder of the other pane")
    func submits() async throws {
        tab.selection = Selection(names: Set(["file", "folder", ".hidden", "gone"].map(name)))
        #expect(state == .enabled)
        window.perform(.copyToOtherPane)
        tab.selection = Selection()
        try await engine.settle()
        let spec = JobSpec(
            operation: .copy(
                sources: [
                    SourceRef(location: try location("a", "folder")), SourceRef(location: try location("a", "file")),
                ], destinationDirectory: try location("b")),
            conflictPolicy: .ask)
        #expect(engine.requests == [.submit(spec)])
    }

    @Test("The transfer panel opens, and a prompt says why, only if the engine does not take the job")
    func refused() async throws {
        tab.selection.select(name("file"))
        window.perform(.copyToOtherPane)
        try await until { !engine.requests.isEmpty }
        guard case .submit(let spec)? = engine.requests.first else { throw NotMet() }
        let job = UUID()
        try await engine.next(.submit(spec)).reply(.jobID(job))
        try await engine.next(.listJobs).reply(.jobs([transferJob(job, .running)]))
        try await engine.settle()
        #expect(window.bottomPanel.tab == nil && window.fileCommands.prompt == nil)
        #expect(window.transfers?.origin(of: job) == window.id)

        window.perform(.copyToOtherPane)
        try await engine.next(.submit(spec)).fail(.timedOut)
        // Its answer is the reason that the panel shows.
        try await engine.next(.listJobs).fail(.timedOut)
        try await engine.settle()
        #expect(window.bottomPanel.tab == .transfers)
        #expect(window.fileCommands.prompt?.kind == .failed(.copy, .timedOut))
        #expect(window.transfers?.problems == [.listUnavailable(.timedOut)])
    }

    @Test("From the second pane it goes to the first")
    func otherDirection() async throws {
        window.panes.second.currentTab.navigate(to: try location("a"))
        let second = window.panes.second.currentTab
        let changes = second.listing.changes
        second.listing.list(second.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
        tab.navigate(to: try location("b"))
        window.perform(.switchPane)
        #expect(state == .disabled(.nothingSelected))
        second.selection.select(name("file"))
        window.perform(.copyToOtherPane)
        try await engine.settle()
        let copy = JobSpec.Operation.copy(
            sources: [SourceRef(location: try location("a", "file"))], destinationDirectory: try location("b"))
        #expect(engine.requests == [.submit(JobSpec(operation: copy))])
    }

    @Test("A selection that is not shown submits nothing")
    func notShown() async throws {
        tab.selection.select(name("gone"))
        window.perform(.copyToOtherPane)
        try await engine.settle()
        #expect(engine.requests.isEmpty)
    }

    @Test("Without a selection, and at the parent row, there is nothing to copy")
    func nothingSelected() {
        #expect(state == .disabled(.nothingSelected))
        window.settings.showsParentFolderRow = true
        tab.goToParentRow()
        #expect(window.isAtParentRow(tab))
        #expect(state == .disabled(.nothingSelected))
    }

    @Test("A read-only destination is the reason, a read-only source is none")
    func readOnly() {
        tab.selection.select(name("file"))
        var readOnly = Capabilities.inMemoryDefault
        readOnly.readOnly = true
        tab.capabilities = readOnly
        #expect(state == .enabled)
        window.panes.second.currentTab.capabilities = readOnly
        #expect(state == .disabled(.readOnly))
    }

    @Test("Servers are not available yet, on either side", arguments: [PaneSide.first, .second])
    func remote(side: PaneSide) throws {
        window.pane(side).currentTab.navigate(to: try location("a", in: .connection(UUID())))
        tab.selection.select(name("file"))
        #expect(state == .disabled(.notAvailableYet))
    }
}
