import AppCore
import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private typealias Fixtures = TransferFixtures

private final class CountingTransferTable: TransferTable {
    var reloads = 0
    /// How often all rows were looked through.
    var passes = 0

    override func enumerateAvailableRowViews(_ handler: (NSTableRowView, Int) -> Void) {
        passes += 1
        super.enumerateAvailableRowViews(handler)
    }

    override func reloadData() {
        reloads += 1
        super.reloadData()
    }

    override func reloadData(forRowIndexes rows: IndexSet, columnIndexes columns: IndexSet) {
        reloads += 1
        super.reloadData(forRowIndexes: rows, columnIndexes: columns)
    }
}

private struct StateCase: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var job: Job
    var text: String
    var action: TransferRowContent.Action?
}

/// As the table formats them, in the locale of the Mac.
private func bytes(_ count: Int64) -> String { count.formatted(ByteCountFormatStyle(style: .file)) }
private let half = 0.5.formatted(.percent.precision(.fractionLength(0)))

private let summary = JobSummary(
    warned: 0, frequentErrors: [.init(error: .readOnly, count: 2)], warnings: [])
private let reason = VFSError.readOnly.transferReason!

private let states: [StateCase] = [
    StateCase(testDescription: "waiting", job: Fixtures.job("a", .queued), text: "Waiting", action: .cancel),
    StateCase(
        testDescription: "active", job: Fixtures.job("a", .running), text: "\(bytes(2_000_000)) of \(bytes(3_200_000))",
        action: .pause),
    StateCase(
        testDescription: "paused", job: Fixtures.job("a", .paused, pause: .user), text: "Paused", action: .resume),
    StateCase(
        testDescription: "full", job: Fixtures.job("a", .paused, pause: .destinationFull),
        text: "destination is full", action: .resume),
    StateCase(
        testDescription: "restored", job: Fixtures.job("a", .paused, pause: .restoredPaused),
        text: "Paused after a restart", action: .resume),
    StateCase(
        testDescription: "offline", job: Fixtures.job("a", .waitingForConnection), text: "Waiting for connection",
        action: nil),
    StateCase(
        testDescription: "decision", job: Fixtures.job("a", .running, counters: Fixtures.counters(decisions: 1)),
        text: "Needs decision", action: nil),
    StateCase(
        testDescription: "failed", job: Fixtures.job("a", .failed, summary: summary), text: "Failed: \(reason)",
        action: .retry),
    StateCase(
        testDescription: "errors",
        job: Fixtures.job(
            "a", .completedWithErrors, counters: Fixtures.counters(items: 3, failed: 2), summary: summary),
        text: "2 items failed: \(reason)", action: .retry),
    StateCase(
        testDescription: "done", job: Fixtures.job("a", .completed, finishedAt: Date()), text: "done ",
        action: .reveal),
    StateCase(testDescription: "cancelled", job: Fixtures.job("a", .cancelled), text: "Cancelled", action: nil),
]

@MainActor
@Suite(.tags(.app))
struct Unit_App_TransfersTable {
    @Test("Each state has its text and its action", arguments: states)
    fileprivate func state(_ state: StateCase) async throws {
        let pane = await TransfersPane([state.job])
        defer { pane.close() }

        #expect(try pane.detail(0).contains(state.text))
        let action = try pane.cell(0, "action", as: TransferActionCell.self)
        #expect(action.action == state.action)
        #expect(action.button.isHidden == (state.action == nil))
        if state.action != nil {
            #expect(action.button.accessibilityLabel()?.contains("a") == true)
        }
        let row = try #require(pane.table.rowView(atRow: 0, makeIfNecessary: true))
        #expect(row.accessibilityLabel()?.hasPrefix("a, ") == true)
        #expect(row.accessibilityLabel()?.contains(state.text) == true)
    }

    @Test("The retry of a job with some failures says that only those are tried again")
    func retryLabel() async throws {
        let pane = await TransfersPane([
            Fixtures.job("a", .failed, summary: summary),
            Fixtures.job("b", .completedWithErrors, counters: Fixtures.counters(failed: 1), summary: summary),
        ])
        defer { pane.close() }

        let failed = try pane.cell(0, "action", as: TransferActionCell.self).button.accessibilityLabel()
        let partly = try pane.cell(1, "action", as: TransferActionCell.self).button.accessibilityLabel()
        #expect(failed == "Retry a")
        #expect(partly == "Retry only the failed items of b")
        #expect(try pane.cell(0, "route", as: TransferTextCell.self).toolTip == "readOnly")
    }

    @Test("A press sends one request or calls one callback")
    func press() async throws {
        let jobs = [
            Fixtures.job("running", .running), Fixtures.job("paused", .paused, pause: .user),
            Fixtures.job("failed", .failed), Fixtures.job("waiting", .queued),
            Fixtures.job("done", .completed, finishedAt: Date()),
        ]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }
        var cancelled: [[JobID]] = []
        var revealed: [Location] = []
        pane.controller.onCancelRequest = { cancelled.append($0) }
        pane.controller.onReveal = { revealed.append($0) }

        for row in jobs.indices {
            try pane.cell(row, "action", as: TransferActionCell.self).button.click()
        }
        try await pane.wait { pane.engine.requests.count == 3 }

        #expect(
            Set(pane.engine.requests.map { "\($0)" })
                == Set([
                    "\(Request.pause(jobs[0].id))", "\(Request.resume(jobs[1].id))",
                    "\(Request.retryFailed(jobs[2].id))",
                ]))
        #expect(cancelled == [[jobs[3].id]])
        #expect(revealed == [Fixtures.location("srv/upload")])
    }

    @Test("A row with an open question has Resolve, which calls back with the job")
    func resolve() async throws {
        let job = Fixtures.job("a", .running, counters: Fixtures.counters(decisions: 1))
        let pane = await TransfersPane([job])
        defer { pane.close() }
        var asked: [JobID] = []
        pane.controller.onResolve = { asked.append($0) }

        _ = pane.model.receive(.conflictRaised(Fixtures.conflict(job.id)))

        let cell = try pane.cell(0, "action", as: TransferActionCell.self)
        #expect(cell.action == .resolve)
        #expect(cell.button.title == "Resolve…")
        #expect(cell.button.isBordered)
        #expect(cell.button.accessibilityLabel() == "Resolve the question about a")
        #expect(cell.button.toolTip == "Resolve the question about a")
        cell.layoutSubtreeIfNeeded()
        #expect(cell.button.frame.width >= cell.button.intrinsicContentSize.width)

        cell.button.click()

        #expect(asked == [job.id])
        #expect(pane.engine.requests.isEmpty)

        await pane.model.resolve(Fixtures.conflict(job.id), with: .skip, applyToAll: false)
        #expect(try pane.cell(0, "action", as: TransferActionCell.self).action == nil)
        #expect(cell.button.isHidden)
    }

    @Test("A paused row keeps Resume, and a row without the engine has no Resolve")
    func noResolve() async throws {
        let counters = Fixtures.counters(decisions: 1)
        let jobs = [
            Fixtures.job("a", .paused, pause: .user, counters: counters),
            Fixtures.job("b", .running, counters: counters),
        ]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }
        for job in jobs { _ = pane.model.receive(.conflictRaised(Fixtures.conflict(job.id))) }
        #expect(try pane.cell(0, "action", as: TransferActionCell.self).action == .resume)
        #expect(try pane.cell(1, "action", as: TransferActionCell.self).action == .resolve)

        pane.model.engineChanged(to: .interrupted)

        #expect(try pane.cell(1, "action", as: TransferActionCell.self).action == .cancel)
    }

    @Test("A row that waits for its connection says so and has no Resolve, because no sheet asks then")
    func noResolveWithoutConnection() async throws {
        let job = Fixtures.job("a", .waitingForConnection, counters: Fixtures.counters(decisions: 1))
        let pane = await TransfersPane([job])
        defer { pane.close() }

        _ = pane.model.receive(.conflictRaised(Fixtures.conflict(job.id)))

        #expect(try pane.detail(0) == "Waiting for connection")
        #expect(try pane.cell(0, "action", as: TransferActionCell.self).action == nil)
    }

    @Test("A verifying job has an indeterminate bar and no action")
    func verifying() async throws {
        let job = Fixtures.job("a", .running)
        let pane = await TransfersPane([job])
        defer { pane.close() }
        var progress = Fixtures.progress(job.id, done: 3_200_000)
        progress.runningItems = [
            .init(name: FileName(raw: Data("a".utf8)), bytesDone: 1, size: 1, state: .verifying)
        ]

        _ = pane.model.receive(.jobProgress(progress))

        #expect(try pane.detail(0) == "Verifying…")
        #expect(try pane.cell(0, "progress", as: TransferProgressCell.self).bar == .indeterminate)
        #expect(try pane.cell(0, "action", as: TransferActionCell.self).action == nil)
    }

    @Test("Rows say Waiting while the engine is gone")
    func engineGone() async throws {
        let pane = await TransfersPane([Fixtures.job("a", .running), Fixtures.job("b", .cancelled)])
        defer { pane.close() }

        pane.model.engineChanged(to: .interrupted)

        #expect(try pane.detail(0) == "Waiting")
        #expect(try pane.detail(1) == "Cancelled")
    }

    @Test("Progress is written into the cells and nothing is loaded again")
    func progress() async throws {
        let job = Fixtures.job("a", .running)
        let table = CountingTransferTable()
        let pane = await TransfersPane([job, Fixtures.job("b", .queued)], table: table)
        defer { pane.close() }
        let before = try pane.cell(0, "progress", as: TransferProgressCell.self)
        #expect(table.numberOfRows == 2)
        table.reloads = 0

        _ = pane.model.receive(.jobProgress(Fixtures.progress(job.id, done: 1_600_000)))

        let after = try pane.cell(0, "progress", as: TransferProgressCell.self)
        #expect(after === before)
        #expect(after.percent == half)
        #expect(after.accessibilityValue() as? NSNumber == 0.5)
        #expect(after.accessibilityRole() == .progressIndicator)
        #expect(try pane.detail(0).contains("\(bytes(1_600_000)) of \(bytes(3_200_000))"))
        #expect(try pane.cell(0, "speed", as: TransferTextCell.self).content.text == "\(bytes(2_400_000))/s")
        #expect(!(try pane.cell(0, "timeLeft", as: TransferTextCell.self).content.text.isEmpty))
        #expect(pane.table.rowView(atRow: 0, makeIfNecessary: false)?.accessibilityLabel()?.hasSuffix(half) == true)

        _ = pane.model.receive(
            .jobStateChanged(
                JobStateChange(
                    jobID: job.id, state: .paused, pauseReason: .user, counters: Fixtures.counters(),
                    changedDirectories: [], summary: nil, revision: 1)))
        #expect(try pane.detail(0) == "Paused")
        #expect(table.reloads == 0)
    }

    @Test("The events of one tick are written into the cells in one pass")
    func onePass() async throws {
        let jobs = (0..<5).map { Fixtures.job("\($0)", .running) }
        let table = CountingTransferTable()
        let pane = await TransfersPane(jobs, table: table)
        defer { pane.close() }
        pane.window.update()
        table.passes = 0
        for job in jobs { _ = pane.model.receive(.jobProgress(Fixtures.progress(job.id, done: 1_600_000))) }
        #expect(table.passes == 0)
        for row in jobs.indices {
            #expect(try pane.cell(row, "progress", as: TransferProgressCell.self).percent == half)
        }
        #expect(table.passes == 1)
    }

    @Test("The bar of a finished job goes after a moment")
    func fade() async throws {
        let job = Fixtures.job("a", .running)
        let old = Fixtures.job("b", .completed, finishedAt: Date(timeIntervalSinceNow: -60))
        let pane = await TransfersPane([job, old])
        defer { pane.close() }
        pane.controller.fadeDelay = 0.05
        #expect(try pane.cell(1, "progress", as: TransferProgressCell.self).bar == .hidden)

        _ = pane.model.receive(
            .jobStateChanged(
                JobStateChange(
                    jobID: job.id, state: .completed, pauseReason: nil, counters: Fixtures.counters(),
                    changedDirectories: [], summary: nil, revision: 1)))
        let cell = try pane.cell(0, "progress", as: TransferProgressCell.self)
        #expect(cell.bar == .green)

        try await pane.wait { cell.bar == .hidden }
    }

    @Test("Space pauses, or resumes when nothing runs")
    func space() async throws {
        let jobs = [Fixtures.job("a", .running), Fixtures.job("b", .paused, pause: .user)]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }

        pane.select(0, 1)
        pane.press(.space)
        try await pane.wait { pane.engine.requests.count == 1 }
        pane.select(1)
        pane.press(.space)
        try await pane.wait { pane.engine.requests.count == 2 }

        #expect("\(pane.engine.requests)" == "\([Request.pause(jobs[0].id), .resume(jobs[1].id)])")
    }

    @Test("Delete asks for active jobs and removes finished ones")
    func delete() async throws {
        let jobs = [Fixtures.job("a", .running), Fixtures.job("b", .cancelled)]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }
        var cancelled: [[JobID]] = []
        pane.controller.onCancelRequest = { cancelled.append($0) }

        pane.select(0, 1)
        pane.press(.text("\u{7F}"))
        try await pane.wait { pane.engine.requests.count == 1 }

        #expect(cancelled == [[jobs[0].id]])
        #expect("\(pane.engine.requests)" == "\([Request.removeJobs([jobs[1].id])])")
    }

    @Test("Return reveals the destination, and the table tells of its focus")
    func returnAndFocus() async throws {
        let pane = await TransfersPane([Fixtures.job("a", .running)])
        defer { pane.close() }
        var revealed: [Location] = []
        var focus: [Bool] = []
        pane.window.makeFirstResponder(nil)
        pane.controller.onReveal = { revealed.append($0) }
        pane.controller.onFocusChange = { focus.append($0) }

        pane.controller.focusTable()
        pane.select(0)
        pane.press(.return)
        pane.window.makeFirstResponder(nil)

        #expect(revealed == [Fixtures.location("srv/upload")])
        #expect(focus == [true, false])
    }

    @Test("A row expands to its items, reads more at the end and collapses")
    func expanding() async throws {
        let job = Fixtures.job("a", .running, counters: Fixtures.counters(items: 3))
        let pane = await TransfersPane([job, Fixtures.job("b", .queued)])
        defer { pane.close() }
        pane.engine.answer(
            job.id,
            with: [
                JobItemPage(
                    items: [
                        Fixtures.item(1, of: job.id, "one", .done),
                        Fixtures.item(2, of: job.id, "two", .failed, error: .readOnly),
                    ], hasMore: true),
                JobItemPage(items: [Fixtures.item(3, of: job.id, "three", .running)], hasMore: false),
            ])

        let disclosure = try pane.cell(0, "name", as: TransferNameCell.self).disclosure
        #expect(disclosure.accessibilityLabel() == "Show the items of a")
        disclosure.click()
        try await pane.wait { pane.table.numberOfRows == 5 }

        #expect("\(pane.engine.requests)" == "\([Request.jobItems(job.id, page: 0), .jobItems(job.id, page: 1)])")
        #expect(try (0..<5).map(pane.name) == ["a", "one", "two", "three", "b"])
        #expect(try pane.detail(1) == "Done")
        #expect(try pane.detail(2) == "Failed: \(reason)")
        #expect(try pane.cell(2, "action", as: TransferActionCell.self).action == nil)
        #expect(try pane.cell(3, "name", as: TransferNameCell.self).disclosure.isHidden)

        pane.select(0)
        pane.press(.left)
        #expect(pane.table.numberOfRows == 2)
        #expect(pane.model.items(of: job.id) == nil)
        pane.press(.right)
        try await pane.wait { pane.table.numberOfRows == 5 }
    }

    @Test("After Retry an expanded row reads its items again and shows the new one")
    func retry() async throws {
        let job = Fixtures.job("a", .failed, summary: summary)
        let pane = await TransfersPane([job])
        defer { pane.close() }
        pane.engine.answer(
            job.id,
            with: [JobItemPage(items: [Fixtures.item(1, of: job.id, "a", .failed)], hasMore: false)])
        pane.controller.toggle(job.id)
        try await pane.wait { pane.table.numberOfRows == 2 }
        pane.engine.answer(
            job.id,
            with: [JobItemPage(items: [Fixtures.item(7, of: job.id, "a", .pending)], hasMore: false)])

        try pane.cell(0, "action", as: TransferActionCell.self).button.click()
        try await pane.wait { pane.controller.rows.last == .item(job.id, 7) }

        #expect(
            "\(pane.engine.requests)"
                == "\([Request.jobItems(job.id, page: 0), .retryFailed(job.id), .jobItems(job.id, page: 0)])")
        #expect(try pane.detail(1) == "Waiting")
    }

    @Test("The selection and the expanded rows stay when rows are added, moved and removed")
    func structure() async throws {
        let jobs = ["a", "b", "c"].map { Fixtures.job($0, .queued) }
        let pane = await TransfersPane(jobs)
        defer { pane.close() }
        pane.engine.answer(
            jobs[1].id,
            with: [JobItemPage(items: [Fixtures.item(1, of: jobs[1].id, "item", .pending)], hasMore: false)])
        pane.controller.toggle(jobs[1].id)
        try await pane.wait { pane.table.numberOfRows == 4 }
        pane.select(1, 3)

        let new = Fixtures.job("d", .queued)
        await pane.list([jobs[2], new, jobs[1]])

        #expect(try (0..<4).map(pane.name) == ["c", "d", "b", "item"])
        #expect(pane.table.selectedRowIndexes == IndexSet([0, 2]))
    }

    @Test("A filter shows its jobs, and a job leaves it when its state changes")
    func filter() async throws {
        let jobs = [Fixtures.job("a", .running), Fixtures.job("b", .cancelled)]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }

        pane.controller.filter = .active
        #expect(pane.controller.rows == [.job(jobs[0].id)])

        _ = pane.model.receive(
            .jobStateChanged(
                JobStateChange(
                    jobID: jobs[0].id, state: .failed, pauseReason: nil, counters: Fixtures.counters(),
                    changedDirectories: [], summary: summary, revision: 1)))
        #expect(pane.table.numberOfRows == 0)
        pane.controller.filter = .failed
        #expect(pane.controller.rows == [.job(jobs[0].id)])
    }

    @Test("Only a waiting row is dragged, and only among the waiting rows")
    func reorder() async throws {
        let jobs = [
            Fixtures.job("run", .running), Fixtures.job("one", .queued), Fixtures.job("two", .queued),
            Fixtures.job("three", .queued), Fixtures.job("done", .cancelled),
        ]
        let pane = await TransfersPane(jobs)
        defer { pane.close() }
        let controller = pane.controller

        #expect(controller.tableView(pane.table, pasteboardWriterForRow: 0) == nil)
        #expect(controller.tableView(pane.table, pasteboardWriterForRow: 1) != nil)
        // Above the running row, at its own place and below the finished row.
        #expect(!controller.drop(jobs[3].id, above: 0))
        #expect(!controller.drop(jobs[1].id, above: 1))
        #expect(!controller.drop(jobs[1].id, above: 2))
        #expect(!controller.drop(jobs[1].id, above: 5))

        #expect(controller.drop(jobs[3].id, above: 1))
        try await pane.wait { pane.engine.requests.count == 1 }
        // After the last waiting row, so before what follows it.
        #expect(controller.drop(jobs[1].id, above: 4))
        try await pane.wait { pane.engine.requests.count == 2 }

        #expect(
            "\(pane.engine.requests)"
                == "\([Request.reorder(jobs[3].id, before: jobs[1].id), .reorder(jobs[1].id, before: jobs[4].id)])")
    }

    @Test("The rows to remove and insert leave a longest ordered run in place")
    func difference() {
        let ids = (0..<5).map { _ in TransfersTableController.RowKey.job(JobID()) }
        func check(_ old: [Int], _ new: [Int], removed: IndexSet, inserted: IndexSet) {
            let result = TransfersTableController.difference(from: old.map { ids[$0] }, to: new.map { ids[$0] })
            #expect(result.removed == removed)
            #expect(result.inserted == inserted)
        }
        check([0, 1, 2], [0, 1, 2], removed: [], inserted: [])
        check([0, 1, 2], [0, 3, 2], removed: [1], inserted: [1])
        check([0, 1, 2, 3], [3, 0, 1, 2], removed: [3], inserted: [0])
        check([], [0, 1], removed: [], inserted: [0, 1])
        check([0, 1], [], removed: [0, 1], inserted: [])
    }
}

extension NSButton {
    /// Sends the action as a click does. `performClick` waits in a run loop of its own, which can end the one of the
    /// test runner, and with it the process.
    fileprivate func click() {
        #expect(isEnabled)
        #expect(!isHidden)
        sendAction(action, to: target)
    }
}
