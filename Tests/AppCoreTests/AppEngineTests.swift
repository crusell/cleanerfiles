import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window with /left and /right, whose watchers report nothing, and the engine of the app without a process.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_AppEngine {
    /// `AppEngine` is made before the windows, which need its queue.
    private final class Holder {
        var windows: MainWindows?
    }

    private let double = JobEngineDouble()
    private let updates = AsyncStream.makeStream(of: EngineUpdate.self)
    private let files = InMemoryFileSystem(id: .local)
    private let listed: ListingFileSystem
    private let engine: AppEngine
    private let holder = Holder()
    private let window: MainWindow

    init() async throws {
        for folder in ["left", "right"] { try await files.createDirectory(path(folder)) }
        try await files.writeFile(path("left", "old"), Data())
        listed = ListingFileSystem(files)
        engine = AppEngine(
            jobs: double.engine, updates: updates.stream, listings: { [holder] in holder.windows?.openListings ?? [] },
            directoriesChanged: { [holder] in holder.windows?.directoriesChanged($0) })
        let windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: testServices(listed), transfers: engine.transfers, prompts: engine.prompts,
            conflicts: engine.conflicts
        ) { _ in }
        holder.windows = windows
        window = windows.window(UUID())
    }

    private var left: ListingModel { window.folders.first.tab.listing }
    private var right: ListingModel { window.folders.second.tab.listing }

    private func releaseAll() { for list in 1...12 { listed.release(3, ofList: list) } }

    private func loaded() async throws {
        releaseAll()
        try await until { left.state == .loaded && right.state == .loaded }
        // The updates of a listing reach the pane later.
        try await double.settle()
        #expect(listed.listCount == 2)
    }

    @Test("Nothing is asked before the start, and the queue once after it")
    func start() async throws {
        try await double.settle()
        #expect(double.requests.isEmpty)
        engine.start()
        engine.start()
        let id = UUID()
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running)]))
        try await double.settle()
        #expect(double.requests == [.listJobs])
        #expect(engine.transfers.order == [id])

        updates.continuation.yield(.status(.interrupted))
        try await until { engine.transfers.isWaitingForEngine }
    }

    enum Kind: CaseIterable { case known, unknown, hidden, stale }

    @Test(
        "What a job has written appears in the pane that shows the folder, and no other folder is read",
        arguments: Kind.allCases)
    func newFile(_ kind: Kind) async throws {
        try await loaded()
        engine.start()
        let id = UUID()
        let known =
            kind == .unknown
            ? [] : [transferJob(id, .running, revision: kind == .stale ? 9 : 0, shown: kind != .hidden)]
        try await double.next(.listJobs).reply(.jobs(known))
        try await double.settle()

        try await files.writeFile(path("left", "new"), Data())
        updates.continuation.yield(
            .event(
                transferChange(
                    id, .completed, revision: 5, directories: [try location("left"), try location("elsewhere")])))
        try await until { left.rows.names == ["new", "old"] }
        try await double.settle()
        #expect(listed.listCount == 3)
    }

    @Test("A question of the engine reaches the window")
    func question() async throws {
        window.didOpen()
        engine.start()
        let id = UUID()
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running, decisions: 1)]))
        try await until { engine.transfers.order == [id] }
        let conflict = Conflict(
            jobID: id, itemID: 1, kind: .fileExists, source: nil, destination: nil, remaining: 0)
        updates.continuation.yield(.event(.conflictRaised(conflict)))
        try await until { window.prompts?.prompt(in: window.model.id)?.content == .conflict(conflict) }
        #expect(window.conflicts === engine.conflicts)
    }

    @Test("A listing on this Mac goes on while the engine gets a new session")
    func renewedSession() async throws {
        engine.start()
        try await until { left.state == .loading && right.state == .loading }
        for status in [EngineStatus.running(HelloReply(processID: 1)), .idle, .starting, JobEngineDouble.running] {
            updates.continuation.yield(.status(status))
        }
        try await double.settle()
        #expect(left.state == .loading && right.state == .loading && listed.listCount == 2)
        try await loaded()
        #expect(left.rows.names == ["old"])
    }
}
