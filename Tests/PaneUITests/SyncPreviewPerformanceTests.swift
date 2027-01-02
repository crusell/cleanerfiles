import AppCore
import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// The last criterion of M4-T04: the preview of a plan with 10,000 rows scrolls and changes a row's action without a
/// main-thread block above 100 ms. A step is what one scroll or one change takes on the main thread until it is drawn.
@MainActor
@Suite(.tags(.app), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_App_SyncPreview {
    private static let isStrict = ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1"

    /// Folders that both sides have, each with 99 files.
    private static func plan(_ count: Int) -> [SyncPlanEntry] {
        var entries: [SyncPlanEntry] = []
        entries.reserveCapacity(count)
        let modified = Timestamp(seconds: 1_800_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        func add(
            _ names: [FileName], _ kind: Entry.Kind, _ difference: SyncPlanEntry.Difference,
            _ action: SyncPlanEntry.Action
        ) {
            let item = Entry(
                name: names.last!, kind: kind, size: kind == .file ? 1_234_567 : nil, modified: modified,
                isHidden: false, backendSpecific: [:])
            entries.append(
                SyncPlanEntry(
                    index: entries.count, relativePath: names, kind: kind, left: item,
                    right: difference == .leftOnly ? nil : item, difference: difference, action: action,
                    isConflict: false))
        }
        for folder in 0..<(count / 100) {
            let folderName = FileName(raw: Data("folder \(folder)".utf8))
            add([folderName], .directory, .identical, .skip)
            for file in 0..<99 {
                add(
                    [folderName, FileName(raw: Data("holiday photo \(file).jpg".utf8))], .file,
                    file % 2 == 0 ? .leftOnly : .leftNewer, .copyToRight)
            }
        }
        return entries
    }

    @Test("10,000 rows scroll and change within 100 ms", .timeLimit(.minutes(5)), arguments: [10_000, 100_000])
    func preview(count: Int) async throws {
        let location = Location(fileSystem: .local, path: .root)
        let preview = SyncPreview(spec: SyncSpec(left: location, right: location), entries: Self.plan(count))
        preview.filter = .all
        try #require(preview.rows.count == count)
        let locale = Locale(identifier: "en_GB")
        let style = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)
        let rows = SyncPreviewRows(preview: preview, locale: locale) {
            Date(timeIntervalSince1970: TimeInterval($0.seconds)).formatted(style)
        }
        let controller = SyncPreviewTableController(rows: rows, left: "Site", right: "example.com")

        var load: [Duration] = []
        var window: OffscreenWindow?
        load.append(
            ContinuousClock().measure {
                let made = OffscreenWindow(
                    showing: controller, size: NSSize(width: 1_280, height: 780), deadline: .seconds(240))
                made.update()
                CATransaction.flush()
                window = made
            })
        let shownWindow = try #require(window)
        defer { shownWindow.close() }
        let table = controller.table
        try #require(table.numberOfRows == count)
        // Time for what the new window has put off, which is not part of any measurement.
        try await Task.sleep(for: .milliseconds(500))
        func draw() {
            shownWindow.update()
            CATransaction.flush()
        }

        // From the top to the bottom, page by page.
        let clip = try #require(table.enclosingScrollView).contentView
        let page = table.rows(in: table.visibleRect).length - 1
        try #require(page > 10)
        var scrolls: [Duration] = []
        var scrollCPU: [Duration] = []
        var pinger = Pinger.start()
        for row in stride(from: 0, to: count, by: count == 10_000 ? page : page * 20) {
            let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            scrolls.append(
                ContinuousClock().measure {
                    let y = table.rect(ofRow: row).minY - clip.contentInsets.top
                    clip.scroll(
                        to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin
                    )
                    table.enclosingScrollView!.reflectScrolledClipView(clip)
                    draw()
                })
            scrollCPU.append(.nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - spent)))
            try await Task.sleep(for: .milliseconds(2))
        }
        var blocks = [await pinger.stop().wall]

        // The action of a file, which also changes the checkbox of its folder.
        table.scrollRowToVisible(count / 2 + 3)
        draw()
        let row = count / 2 + 3
        let id = preview.rows[row].id
        try #require(preview.entry(id).action == .copyToRight)
        func change(_ action: () -> Void) async throws -> Duration {
            let time = ContinuousClock().measure {
                action()
                draw()
            }
            // The observation of the controller comes in a task of its own.
            try await Task.sleep(for: .milliseconds(5))
            return time
        }
        var changes: [Duration] = []
        pinger = Pinger.start()
        for turn in 0..<10 {
            changes.append(try await change { controller.choose(turn % 2 == 0 ? .skip : .copyToRight, on: id) })
        }
        blocks.append(await pinger.stop().wall)

        // A folder: its action applies to the 99 files in it, and it closes and opens.
        let folder = preview.rows[count / 2].id
        var folderChanges: [Duration] = []
        pinger = Pinger.start()
        for turn in 0..<4 {
            folderChanges.append(try await change { controller.setIncluded(turn % 2 != 0, on: folder) })
        }
        table.selectRowIndexes([count / 2], byExtendingSelection: false)
        controller.focusTable()
        for turn in 0..<4 {
            let key: TestKey = turn % 2 == 0 ? .left : .right
            folderChanges.append(try await change { shownWindow.sendEvent(key.event(in: shownWindow)) })
        }
        blocks.append(await pinger.stop().wall)
        try #require(table.numberOfRows == count)

        let slow = scrolls.indices.filter { scrolls[$0] > .milliseconds(100) }
        print(
            "Perf_App_SyncPreview: \(count).slow steps (index, wall, CPU) "
                + "\(slow.map { "(\($0), \(scrolls[$0] / .milliseconds(1)), \(scrollCPU[$0] / .milliseconds(1)))" })")
        report("\(count).load", load)
        report("\(count).scrollStep", scrolls)
        report("\(count).scrollStepCPU", scrollCPU)
        report("\(count).changeRow", changes)
        report("\(count).changeFolder", folderChanges)
        report("\(count).scrollBlock", [blocks[0]])
        report("\(count).changeRowBlock", [blocks[1]])
        report("\(count).changeFolderBlock", [blocks[2]])
        let memory = Watchdog.memory()
        print(
            "Perf_App_SyncPreview: \(count).memory \(memory.phys_footprint / 1_000_000) MB, "
                + "peak of the process \(memory.ledger_phys_footprint_peak / 1_000_000) MB")
        if Self.isStrict, count == 10_000 {
            #expect((scrolls + changes).max()! <= .milliseconds(100))
            #expect(blocks[0...1].max()! <= .milliseconds(100))
        }
    }

    private func report(_ name: String, _ values: [Duration]) {
        func ms(_ duration: Duration) -> String { String(format: "%.1f ms", duration / .milliseconds(1)) }
        let sorted = values.sorted()
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        print(
            "Perf_App_SyncPreview: \(name) median \(ms(sorted[sorted.count / 2])), "
                + "p95 \(ms(sorted[(sorted.count * 95 + 99) / 100 - 1])), max \(ms(sorted.last!)), "
                + "n \(values.count), load average \(load.map { String(format: "%.1f", $0) }.joined(separator: " "))")
    }
}
