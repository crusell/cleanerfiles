import AppKit
import ConnectionStore
import EngineProtocol
import Foundation
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A main window over an in-memory tree with a queue of a fake engine.
@MainActor private struct Panel {
    let engine = FakeEngine()
    let transfers: TransferQueueModel
    let window: MainWindow
    let model: TransfersPanelModel

    init(_ jobs: [Job] = []) async {
        let files = InMemoryFileSystem(id: .local)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in AsyncStream { $0.finish() } })
        transfers = await engine.model(jobs)
        window = MainWindows(arguments: [], services: services, transfers: transfers) { _ in }.window(UUID())
        model = TransfersPanelModel(window: window, transfers: transfers)
    }
}

/// Lays the view out without a window, so that nothing shows.
@MainActor private func rendered(_ view: some View) -> NSSize {
    let hosting = NSHostingView(rootView: view.frame(width: 900))
    hosting.layoutSubtreeIfNeeded()
    return hosting.fittingSize
}

/// A text that is missing from the String Catalog shows as its key.
private func expectText(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let isKey = text.isEmpty || text.wholeMatch(of: /[a-z]+(\.[A-Za-z]+)+( %.*)?/) != nil
    #expect(!isKey, "\(text)", sourceLocation: sourceLocation)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TransferViews {
    // MARK: - Toolbar item

    @Test("The toolbar item gives icon, ring, count, dot and accessibility text")
    func toolbarItem() {
        let idle = TransfersToolbarContent(totals: TransferTotals(), failed: 0, needsDecision: false, hasProblem: false)
        #expect(idle.progress == nil && idle.count == 0 && !idle.showsDot)
        expectText(idle.value)

        var totals = TransferTotals(activeJobs: 3, fraction: 0.44)
        let active = TransfersToolbarContent(totals: totals, failed: 0, needsDecision: false, hasProblem: false)
        #expect(active.progress == 0.44 && active.count == 3 && !active.showsDot)
        #expect(active.value.contains("3") && active.value.contains("44"))

        totals = TransferTotals(needsAttention: true)
        let failed = TransfersToolbarContent(totals: totals, failed: 2, needsDecision: false, hasProblem: false)
        #expect(failed.progress == nil && failed.showsDot)
        #expect(failed.value.contains("2"))

        totals = TransferTotals(activeJobs: 1, needsAttention: true)
        let decision = TransfersToolbarContent(totals: totals, failed: 0, needsDecision: true, hasProblem: false)
        #expect(decision.progress == 0 && decision.showsDot)

        let problem = TransfersToolbarContent(
            totals: TransferTotals(), failed: 0, needsDecision: false, hasProblem: true)
        #expect(problem.progress == nil && problem.showsDot)

        let connection = TransfersToolbarContent(
            totals: TransferTotals(), failed: 0, needsDecision: false, hasProblem: false,
            connectionNeedsAttention: true)
        #expect(connection.progress == nil && connection.showsDot)
        let all = [idle, active, failed, decision, problem, connection]
        #expect(Set(all.map(\.value)).count == all.count)
        for content in all { expectText(content.value) }
    }

    @Test("The popover has at most five rows: decisions, then active, then failed")
    func popover() async {
        let engine = FakeEngine()
        let states: [(String, JobState, Int)] = [
            ("done", .completed, 0), ("failed", .failed, 0), ("a", .running, 0), ("b", .queued, 0),
            ("decision", .running, 1), ("c", .queued, 0), ("d", .running, 0), ("late", .failed, 0),
        ]
        let model = await engine.model(states.map { TransferSamples.job($0.0, $0.1, decisions: $0.2) })
        let rows = TransfersPopover.rows(of: model)
        #expect(rows.map(\.name) == ["decision", "a", "b", "c", "d"])
        for row in rows {
            expectText(row.detail.isEmpty ? row.symbolLabel : row.detail)
            expectText(row.symbolLabel)
        }
        #expect(rows[1].fraction == 0.4 && rows[2].fraction == nil)
        #expect(rendered(TransfersPopover(transfers: model, showAll: {})).height > 0)
    }

    @Test("The popover names a problem of the queue")
    func popoverProblem() async {
        let model = await FakeEngine().model([])
        let height = rendered(TransfersPopover(transfers: model, showAll: {})).height
        for problem in [QueueProblem.journalUnavailable(.readOnly), .cacheUnavailable(.readOnly)] {
            _ = model.receive(.queueProblem(problem))
        }
        #expect(rendered(TransfersPopover(transfers: model, showAll: {})).height > height)
    }

    // MARK: - Prepared transfers

    private func prepare(_ names: [String], in prepared: PreparedTransfersModel, to folder: String = "b") {
        prepared.add(
            .copy, names.map { TransferSamples.location("/a/\($0)") }, to: TransferSamples.location("/\(folder)"))
    }

    @Test("The panel shows the Prepared section only while there is something in it, and a banner for its file")
    func preparedSection() async throws {
        let panel = await Panel()
        let prepared = try #require(panel.window.model.prepared)
        func height() -> CGFloat { rendered(PreparedSection(prepared: prepared, start: {})).height }
        #expect(height() == 0)
        prepare(["x"], in: prepared)
        #expect(height() > 34)
        let one = PreparedSection.listHeight(prepared.groups)
        prepare(["y", "z"], in: prepared, to: "c")
        #expect(PreparedSection.listHeight(prepared.groups) > one)
        // The queue keeps its room.
        prepare((0..<100).map(String.init), in: prepared)
        #expect(PreparedSection.listHeight(prepared.groups) == 120)
        #expect(rendered(BottomPanelView(model: panel.model).frame(height: 244)).height == 244)
        prepared.remove(Set(prepared.entries))
        #expect(height() == 0)
    }

    @Test("The popover says how many items are prepared")
    func preparedInPopover() async throws {
        let panel = await Panel()
        let prepared = try #require(panel.window.model.prepared)
        func height() -> CGFloat {
            rendered(TransfersPopover(transfers: panel.transfers, prepared: prepared, showAll: {})).height
        }
        let empty = height()
        prepare(["x", "y"], in: prepared)
        #expect(height() > empty)
        #expect(PreparedSection.count(2).contains("2"))
    }

    @Test("The texts of the Prepared section are in the catalog and differ")
    func preparedTexts() {
        let reasons: [PreparedTransfersModel.Reason] = [
            .sourceIsMissing, .destinationIsMissing, .connectionWasDeleted, .notConnected, .needsOneVolume,
            .nameIsTaken,
            .waitsForAnother,
            .notAccepted(.other(domain: "x", code: 1, message: "")),
        ]
        let problems: [PreparedTransfersModel.Problem] = [
            .damaged(setAsideAs: "old.json"), .newerVersion, .notRead, .notSaved,
        ]
        let banners = problems.map { TransfersBanner($0) }
        let group = PreparedTransfersModel.Group.ID(
            operation: .copy, destination: TransferSamples.location("/b/c"))
        let lists = [
            reasons.map(PreparedSection.text), PreparedTransfers.Policy.allCases.map(PreparedSection.title),
            PreparedTransfer.Operation.allCases.map(PreparedSection.title),
            banners.map(\.text),
            [PreparedSection.go, PreparedSection.count(1), PreparedSection.destination(of: group, server: nil)],
        ]
        for list in lists {
            #expect(Set(list).count == list.count)
            for text in list { expectText(text) }
        }
        for banner in banners {
            #expect(banner.actions == [.dismiss])
            for text in [banner.title, banner.detail] { expectText(text) }
            #expect(rendered(TransfersBannerView(banner: banner) { _ in }).height > 0)
        }
        #expect(banners[0].detail.contains("old.json"))
        #expect(PreparedSection.destination(of: group, server: nil).contains("/b/c"))
        let onServer = PreparedSection.destination(of: group, server: "Web")
        #expect(onServer.contains("/b/c") && onServer.contains("Web"))
        expectText(onServer)
    }

    @Test("The sheets for saved lists show, and their texts are in the catalog and differ")
    func transferLists() async throws {
        let panel = await Panel()
        let prepared = try #require(panel.window.model.prepared)
        #expect(rendered(SaveListView(prepared: prepared, save: { _, _ in }, close: {})).height > 0)
        #expect(rendered(ManageListsView(prepared: prepared, close: {})).height > 0)

        let reasons: [CommandState.DisabledReason] = [
            .nothingPrepared, .moveIsPrepared, .listsAreNotRead, .noTransferLists,
        ]
        let texts =
            reasons.map { TransferListTexts.reason($0) ?? "" } + [
                TransferListTexts.text(of: .nameIsTaken) ?? "", TransferListTexts.menu, TransferListTexts.name,
                TransferListTexts.cancel, TransferListTexts.replaceTitle("Site"), TransferListTexts.deleteTitle("Site"),
                TransferListTexts.summary(
                    of: SavedTransferList(name: "Site", transfers: PreparedTransfers(entries: [], policy: .skip))),
            ]
        #expect(Set(texts).count == texts.count)
        for text in texts { expectText(text) }
        #expect(texts[8].contains("Site") && texts[9].contains("Site"))
        #expect(rendered(TransferListsMenu(window: panel.window.model)).height > 0)
        #expect(Command.openTransferList("Site").title.contains("Site"))
    }

    // MARK: - Panel

    @Test("Header: filter titles with counts, totals marked while they are estimates, Pause All or Resume All")
    func header() async {
        let panel = await Panel([TransferSamples.job("a", .paused), TransferSamples.job("b", .completed)])
        for filter in TransferFilter.allCases { expectText(TransfersHeader.title(of: filter, count: 7)) }
        #expect(TransfersHeader.title(of: .all, count: 7).contains("7"))
        #expect(TransfersHeader.total(TransferTotals()) == nil)
        var totals = TransferTotals(activeJobs: 1, bytesPerSecond: 2_000_000, secondsLeft: 120)
        let exact = TransfersHeader.total(totals)
        (totals.secondsLeft, totals.areEstimates) = (nil, true)
        let estimate = TransfersHeader.total(totals)
        totals.areEstimates = false
        let speed = TransfersHeader.total(totals)
        #expect(Set([exact, estimate, speed].compactMap { $0 }).count == 3)
        #expect(TransfersHeader.pausing(panel.transfers) == .resume)
        #expect(TransfersHeader.hasCompleted(panel.transfers))
        #expect(rendered(TransfersHeader(model: panel.model)).height == 34)
    }

    @Test("Pause All is offered while something is active, and nothing when the queue is empty")
    func pausing() async {
        let panel = await Panel([TransferSamples.job("a", .running), TransferSamples.job("b", .paused)])
        #expect(TransfersHeader.pausing(panel.transfers) == .pause)
        #expect(!TransfersHeader.hasCompleted(panel.transfers))
        let empty = await Panel()
        #expect(TransfersHeader.pausing(empty.transfers) == nil)
    }

    @Test("The empty state and the whole panel render with texts from the catalog")
    func emptyState() async {
        let panel = await Panel()
        expectText(TransfersEmptyState.title)
        let text = TransfersEmptyState.text(.cleaner)
        expectText(text)
        #expect(text.contains("F5"))
        #expect(text.localizedCaseInsensitiveContains("drag"))
        #expect(rendered(TransfersEmptyState(shortcuts: .cleaner)).height > 0)
        #expect(rendered(BottomPanelView(model: panel.model).frame(height: 244)).height == 244)
    }

    @Test("Each banner renders with texts from the catalog and offers its actions")
    func banners() async {
        let panel = await Panel()
        let problems: [(TransferProblem, [TransfersBanner.Action])] = [
            (.journalReplaced(oldJournal: "/tmp/old.sqlite"), [.discard]),
            (.journalUnavailable(.insufficientSpace), [.tryAgain]),
            (.cacheUnavailable(.insufficientSpace), [.dismiss]),
            (.engineStopped, [.tryAgain]),
            (.listUnavailable(.insufficientSpace), [.tryAgain]),
        ]
        var titles: Set<String> = []
        for (problem, actions) in problems {
            let banner = TransfersBanner(problem)
            #expect(banner.actions == actions)
            for text in [banner.title, banner.text] + actions.map(\.title) { expectText(text) }
            #expect(!banner.detail.isEmpty)
            titles.insert(banner.title)
            #expect(rendered(TransfersBannerView(banner: banner) { _ in }).height > 0)
        }
        #expect(titles.count == problems.count)
        #expect(TransfersBanner(problems[0].0).detail.contains("/tmp/old.sqlite"))
        _ = panel
    }

    @Test("Try Again reopens the queue, Discard Queue only closes its banner")
    func bannerActions() async throws {
        let panel = await Panel()
        panel.engine.status = .stopped
        panel.transfers.engineChanged(to: .stopped)
        _ = panel.transfers.receive(.queueProblem(.journalUnavailable(.insufficientSpace)))
        _ = panel.transfers.receive(.queueProblem(.journalReplaced(oldJournal: "/tmp/old.sqlite")))
        let before = panel.engine.requests.count
        await panel.model.perform(.tryAgain, on: .engineStopped)
        #expect(panel.engine.relaunches == 1 && panel.engine.renewals == 1)
        #expect(panel.engine.requests.count > before)
        let replaced = TransferProblem.journalReplaced(oldJournal: "/tmp/old.sqlite")
        await panel.model.perform(.discard, on: replaced)
        #expect(!panel.transfers.problems.contains(replaced))
    }

    @Test("Cancelling active jobs asks first")
    func cancelling() async {
        let job = TransferSamples.job("a", .running)
        let panel = await Panel([job])
        panel.model.cancelRequest = [job.id]
        #expect(!panel.engine.requests.contains { if case .cancel = $0 { true } else { false } })
        await panel.model.cancel([job.id])
        #expect(panel.engine.requests.contains { if case .cancel(job.id) = $0 { true } else { false } })
    }

    @Test("Reveal opens the folder in the active pane, and the close button hides the panel")
    func revealAndClose() async {
        let panel = await Panel()
        panel.window.model.activePane = .second
        panel.window.model.bottomPanel.tab = .transfers
        let folder = TransferSamples.location("srv/upload")
        panel.model.reveal(folder)
        #expect(panel.window.model.pane(.second).currentTab.location == folder)
        panel.model.close()
        #expect(panel.window.model.bottomPanel.tab == nil)
    }

    @Test("PaneChrome gives the panel only to a window with a queue")
    func slot() async {
        let panel = await Panel()
        #expect(PaneChrome().bottomPanel(in: panel.window) is NSHostingController<BottomPanelView>)
    }

    @Test("The table of the panel takes the focus when the model says so")
    func focus() async throws {
        let panel = await Panel([TransferSamples.job("a", .running)])
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Never ordered in, so it does not show and takes nothing from the user.
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 244), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentViewController = PaneChrome().bottomPanel(in: panel.window)
        window.setContentSize(NSSize(width: 900, height: 244))
        panel.window.model.bottomPanelHasFocus = true
        let deadline = ContinuousClock.now + .seconds(10)
        while !(window.firstResponder is NSTableView) {
            try #require(ContinuousClock.now < deadline, "The table did not take the focus")
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Dock

    @Test("The Dock tile is drawn only when the shown value changes")
    func dock() async {
        let engine = FakeEngine()
        let id = JobID()
        let model = await engine.model([])
        var drawn: [Int?] = []
        let dock = DockProgress(transfers: model) { drawn.append($0) }
        #expect(drawn.isEmpty)
        engine.jobs = [TransferSamples.job("a", .running, id: id)]
        await model.load()
        #expect(drawn == [40])
        func progress(_ done: UInt64) {
            _ = model.receive(
                .jobProgress(
                    JobProgress(
                        jobID: id, bytesDone: done, bytesTotal: 10_000, itemsDone: 0, itemsTotal: 1,
                        totalsAreEstimates: false, bytesPerSecond: 1, secondsLeft: 1, runningItems: [])))
        }
        progress(5_000)
        progress(5_001)
        progress(5_002)
        #expect(drawn == [40, 50])
        engine.jobs = []
        await model.load()
        #expect(drawn == [40, 50, nil])
        _ = dock
    }

    // MARK: - Eject

    @Test("The eject alerts have texts from the catalog, with the number of transfers")
    func ejectAlerts() {
        let prompts: [EjectModel.Prompt] = [
            .cancelTransfers(volume: "Disk", jobs: 2), .inUse(volume: "Disk"),
            .failed(volume: "Disk", .insufficientSpace),
        ]
        for prompt in prompts {
            let content = EjectAlertContent(prompt)
            for text in [content.title, content.message, content.confirm] { expectText(text) }
        }
        #expect(EjectAlertContent(prompts[0]).title == "Cancel 2 transfers and eject?")
        #expect(
            EjectAlertContent(.cancelTransfers(volume: "Disk", jobs: 1)).title == "Cancel 1 transfer and eject?")
        #expect(EjectAlertContent(prompts[1]).message.contains("Disk"))
    }
}
