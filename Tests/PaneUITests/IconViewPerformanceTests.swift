import AppCore
import AppKit
import Foundation
import InMemoryFS
import LocalFS
import TestSupport
import Testing
import VFS

@testable import PaneUI

/// testing.md section 14. In a window outside the screen, with the icons and thumbnails of the system.
@MainActor
@Suite(.tags(.app), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_App_IconView {
    private static let runs = 5
    private static let count = 100_000
    private static let isStrict = ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1"

    @Test(
        "No block above 100 ms while a folder of 100,000 files loads and is scrolled through", .timeLimit(.minutes(20)))
    func folder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Perf_App_PaneLoad.makeLargeFolder(folder, count: Self.count)
        let location = Location(fileSystem: .local, path: try Perf_App_PaneLoad.path(folder))

        var loadBlocks: [Duration] = []
        var scrollBlocks: [Duration] = []
        var loadTimes: [Duration] = []
        var applies: [Duration] = []
        var selectAll: [Duration] = []
        for _ in 0..<Self.runs {
            let tab = TabModel(location: location)
            tab.viewMode = .icons
            let model = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: location)))
            let controller = IconViewController(tab: tab, window: model)
            let window = OffscreenWindow(
                showing: controller, size: NSSize(width: 1_280, height: 780), deadline: .seconds(240))
            defer { window.close() }
            controller.didMeasure = { interval, duration in
                if "\(interval)" == "apply" { applies.append(duration) }
            }
            let clip = controller.scrollView.contentView
            func scroll(toY y: CGFloat) {
                let bounds = NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)
                clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                controller.scrollView.reflectScrolledClipView(clip)
                window.update()
                CATransaction.flush()
            }
            try await Task.sleep(for: .milliseconds(500))

            var pinger = Pinger.start()
            let start = ContinuousClock.now
            tab.listing.list(location.path, on: LocalFS())
            var step = 0
            while tab.listing.state != .loaded || controller.dataSource.rows.order.count < Self.count {
                // Jumps all over what has arrived, so that batches are applied to a view that is scrolled.
                step += 1
                scroll(toY: CGFloat((step * 7_919) % 997) / 997 * controller.grid.frame.height)
                try await Task.sleep(for: .milliseconds(5))
                try #require(ContinuousClock.now - start < .seconds(60))
            }
            loadTimes.append(ContinuousClock.now - start)
            loadBlocks.append(await pinger.stop().wall)
            #expect(controller.grid.numberOfItems(inSection: 0) == Self.count)

            pinger = Pinger.start()
            for step in 0..<200 {
                scroll(toY: controller.grid.frame.height * CGFloat(step) / 200)
                try await Task.sleep(for: .milliseconds(2))
            }
            scroll(toY: controller.grid.frame.height / 2)
            for _ in 0..<120 {
                scroll(toY: clip.bounds.minY + 60)
                try await Task.sleep(for: .milliseconds(2))
            }
            scrollBlocks.append(await pinger.stop().wall)

            selectAll.append(
                ContinuousClock().measure {
                    controller.grid.selectAll(nil)
                    window.update()
                })
            #expect(controller.grid.selectionIndexes.count == Self.count)
        }
        try report([
            "load.block": loadBlocks, "scroll.block": scrollBlocks, "load.total": loadTimes, "apply": applies,
            "selectAll": selectAll,
        ])
        if Self.isStrict {
            #expect((loadBlocks + scrollBlocks).max()! <= .milliseconds(100))
        }
    }

    @Test("A small change of a folder of 100,000 files blocks at most 100 ms", .timeLimit(.minutes(5)))
    func smallChange() async throws {
        let grid = IconGrid()
        let source = NumberedItems()
        source.count = Self.count
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = IconMetrics(iconSize: 64, textSize: 13).itemSize
        grid.collectionViewLayout = layout
        grid.register(IconItem.self, forItemWithIdentifier: IconItem.identifier)
        grid.dataSource = source
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1_280, height: 780))
        scrollView.documentView = grid
        let window = OffscreenWindow(showing: Self.controller(of: scrollView), deadline: .seconds(240))
        defer { window.close() }
        var times: [Duration] = []
        for run in 0..<20 {
            let rows = IndexSet((0..<100).map { ($0 * 7_919 + run) % Self.count })
            times.append(
                ContinuousClock().measure {
                    #expect(grid.updateRows(removing: [], inserting: rows) { source.count += rows.count })
                    window.update()
                })
        }
        try report(["smallChange": times])
        if Self.isStrict {
            #expect(times.max()! <= .milliseconds(100))
        }
    }

    private static func controller(of view: NSView) -> NSViewController {
        let controller = NSViewController()
        controller.view = view
        return controller
    }

    private func report(_ values: [String: [Duration]]) throws {
        var results: [String: Double] = [:]
        for (name, durations) in values.sorted(by: { $0.key < $1.key }) {
            let sorted = durations.map { $0 / .milliseconds(1) }.sorted()
            results["\(name).median_ms"] = sorted[sorted.count / 2]
            results["\(name).max_ms"] = sorted.last!
            print(
                "Perf_App_IconView: \(name) median \(String(format: "%.2f", sorted[sorted.count / 2])) ms, "
                    + "max \(String(format: "%.2f", sorted.last!)) ms, n \(sorted.count)")
        }
        try writePerfResults(results, of: "Perf_App_IconView")
    }
}

private final class NumberedItems: NSObject, NSCollectionViewDataSource {
    var count = 0

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { count }

    func collectionView(
        _ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        collectionView.makeItem(withIdentifier: IconItem.identifier, for: indexPath)
    }
}
