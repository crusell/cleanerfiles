import AppCore
import AppKit
import EngineProtocol
import Foundation
import Synchronization
import Testing
import VFS

@testable import PaneUI

/// An engine that answers `listJobs` and `jobItems` from given values and records the other requests.
final class FakeTransferEngine: Sendable {
    private struct State {
        var jobs: [Job] = []
        var pages: [JobID: [JobItemPage]] = [:]
        var requests: [Request] = []
    }

    private let state = Mutex(State())

    var jobs: [Job] {
        get { state.withLock { $0.jobs } }
        set { state.withLock { $0.jobs = newValue } }
    }

    func answer(_ job: JobID, with pages: [JobItemPage]) {
        state.withLock { $0.pages[job] = pages }
    }

    /// Without `listJobs`.
    var requests: [Request] { state.withLock { $0.requests } }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                state.withLock { state in
                    if case .listJobs = request { return .jobs(state.jobs) }
                    state.requests.append(request)
                    if case .jobItems(let job, let page) = request {
                        let pages = state.pages[job] ?? []
                        return .jobItems(page < pages.count ? pages[page] : JobItemPage(items: [], hasMore: false))
                    }
                    return .done
                }
            }, status: { .idle }, renewSession: {}, allowRelaunch: {})
    }
}

enum TransferFixtures {
    static func location(_ path: String, on fileSystem: FileSystemID = .local) -> Location {
        let names = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
        return Location(fileSystem: fileSystem, path: try! VFSPath(components: names))
    }

    static func counters(
        items: Int = 1, failed: Int = 0, bytes: UInt64 = 3_200_000, done: UInt64 = 2_000_000, decisions: Int = 0
    ) -> JobCounters {
        JobCounters(
            expansionComplete: true, itemsTotal: items, itemsDone: 0, itemsFailed: failed, itemsSkipped: 0,
            bytesTotal: bytes, bytesDone: done, pendingDecisions: decisions)
    }

    static func job(
        _ name: String, _ state: JobState, pause: JobPauseReason? = nil, counters: JobCounters = counters(),
        summary: JobSummary? = nil, finishedAt: Date? = nil, id: JobID = JobID()
    ) -> Job {
        let spec = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: location("Users/a/Documents/\(name)"))],
                destinationDirectory: location("srv/upload")))
        return Job(
            id: id, spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: state,
            pauseReason: pause, counters: counters, createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
            finishedAt: finishedAt, summary: summary)
    }

    static func progress(_ job: JobID, done: UInt64, speed: Double = 2_400_000) -> JobProgress {
        JobProgress(
            jobID: job, bytesDone: done, bytesTotal: 3_200_000, itemsDone: 0, itemsTotal: 1,
            totalsAreEstimates: false, bytesPerSecond: speed, secondsLeft: 5, runningItems: [])
    }

    static func conflict(_ job: JobID, item: JobItemID = 1) -> Conflict {
        Conflict(jobID: job, itemID: item, kind: .fileExists, source: nil, destination: nil, remaining: 0)
    }

    static func item(
        _ id: JobItemID, of job: JobID, _ name: String, _ state: JobItem.State, error: VFSError? = nil,
        warnings: [String] = []
    ) -> JobItem {
        JobItem(
            id: id, jobID: job, kind: .file, action: .copy, source: location("Users/a/Documents/\(name)"),
            destination: location("srv/upload/sub/\(name)"), size: 100, bytesDone: 50, state: state, lastError: error,
            conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
            warnings: warnings, previousAttributes: nil)
    }
}

/// A transfers table over a filled model, in a window that is not on any screen.
@MainActor struct TransfersPane {
    let engine = FakeTransferEngine()
    let model: TransferQueueModel
    let controller: TransfersTableController
    let window: OffscreenWindow

    var table: TransferTable { controller.table }

    init(
        _ jobs: [Job], table: TransferTable = TransferTable(), size: NSSize = NSSize(width: 1_100, height: 500)
    ) async {
        engine.jobs = jobs
        model = TransferQueueModel(engine: engine.engine)
        await model.load()
        controller = TransfersTableController(transfers: model, table: table)
        controller.reducesMotion = { true }
        window = OffscreenWindow(showing: controller, size: size)
        window.update()
    }

    func close() { window.close() }

    /// Reads the queue again, as after a change of it.
    func list(_ jobs: [Job]) async {
        engine.jobs = jobs
        await model.load()
        window.update()
    }

    func cell<Cell: NSView>(_ row: Int, _ column: String, as type: Cell.Type = Cell.self) throws -> Cell {
        window.update()
        let index = table.column(withIdentifier: NSUserInterfaceItemIdentifier(column))
        return try #require(table.view(atColumn: index, row: row, makeIfNecessary: true) as? Cell)
    }

    func detail(_ row: Int) throws -> String {
        try cell(row, "route", as: TransferTextCell.self).content.text
    }

    func name(_ row: Int) throws -> String {
        try cell(row, "name", as: TransferNameCell.self).name.content.text
    }

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        window.makeFirstResponder(table)
        window.sendEvent(key.event(flags, in: window))
    }

    func select(_ rows: Int...) {
        table.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
    }

    /// For what a command or a request for items does after the call has returned.
    func wait(
        at location: SourceLocation = #_sourceLocation, until condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        // As in `eventually`: a turn on the main thread can take over a second here.
        var turns = 0
        while !condition() {
            turns += 1
            try #require(
                turns < 50 || ContinuousClock.now < deadline, "The condition was not met in time",
                sourceLocation: location)
            try await Task.sleep(for: .milliseconds(1))
            window.update()
        }
    }
}
