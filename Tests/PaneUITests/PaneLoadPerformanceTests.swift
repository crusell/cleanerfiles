import AppCore
import AppKit
import Foundation
import LocalFS
import Synchronization
import TestSupport
import Testing
import UniformTypeIdentifiers
import VFS

@testable import PaneUI

/// testing.md section 14. The accepted values are in `Tests/Perf/baseline.json`; a later roadmap task owns the writer for
/// `.build/perf` and the comparison.
///
/// The intervals are the "apply" and "release" signposts of `ListViewController`. `OSLogStore` does not return the
/// signposts of its own process, so the controller times the same intervals with `ContinuousClock`. "release" lies inside
/// "apply", so the sum of the two, which is the value of a batch, counts it twice.
@MainActor
@Suite(.tags(.app), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_App_PaneLoad {
    private static let runs = 5
    private static let count = 100_000
    private static let isStrict = ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1"

    // MARK: 1. A real folder

    @Test(
        "No block above 100 ms while a folder of 100,000 files loads and is scrolled through", .timeLimit(.minutes(20)))
    func folderLoad() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.makeLargeFolder(folder, count: Self.count)
        let location = Location(fileSystem: .local, path: try Self.path(folder))

        var loadBlocks: [Pinger.Block] = []
        var scrollBlocks: [Pinger.Block] = []
        var loadTimes: [Duration] = []
        var applies: [Duration] = []
        for run in 0..<Self.runs {
            let pane = MeasuredPane(at: location, clock: ContinuousClock(), icons: LocalIcons())
            defer { pane.close() }

            try await pane.settle()
            var pinger = Pinger.start()
            let start = ContinuousClock.now
            pane.tab.listing.list(location.path, on: LocalFS())
            var step = 0
            while pane.state != .loaded {
                // Jumps all over what has arrived, so that batches are applied to a list that is scrolled.
                if pane.table.numberOfRows > 0 {
                    step += 1
                    pane.scroll(to: (step * 7_919) % pane.table.numberOfRows)
                }
                try await Task.sleep(for: .milliseconds(5))
                if ContinuousClock.now - start > .seconds(60) { break }
            }
            loadTimes.append(ContinuousClock.now - start)
            loadBlocks.append(await pinger.stop())
            try #require(pane.table.numberOfRows == Self.count)
            applies += pane.applies
            if run == 0 {
                pane.expectDrawn()
            }

            pinger = Pinger.start()
            // Page by page over the whole list, then as a wheel would.
            for step in 0..<200 {
                pane.scroll(to: step * (Self.count / 200))
                try await Task.sleep(for: .milliseconds(2))
            }
            pane.scroll(to: Self.count / 2)
            for _ in 0..<120 {
                pane.scroll(by: 60)
                try await Task.sleep(for: .milliseconds(2))
            }
            scrollBlocks.append(await pinger.stop())
        }
        report("folder.load.block", loadBlocks)
        report("folder.scroll.block", scrollBlocks)
        report("folder.load.total", loadTimes)
        report("folder.load.apply", applies)
        reportProcess("folder")
        if Self.isStrict {
            #expect((loadBlocks + scrollBlocks).map(\.wall).max()! <= .milliseconds(100))
        }
    }

    // MARK: 2. Batches

    @Test("A batch of 1,000 rows, scrolled, is applied within 33 ms (p95) and 50 ms", .timeLimit(.minutes(20)))
    func batches() async throws {
        let entries = Self.entries(Self.count)
        let batches = stride(from: 0, to: entries.count, by: 1_000).map { Array(entries[$0..<($0 + 1_000)]) }

        var samples: [(size: Int, apply: Duration, release: Duration, cpu: Duration)] = []
        var medians: [Duration] = []
        var blocks: [Pinger.Block] = []
        for _ in 0..<Self.runs {
            let pane = MeasuredPane(clock: NoWaitClock())
            defer { pane.close() }
            let files = ListingFileSystem(InMemoryFileSystem(), batches: batches)
            pane.tab.listing.list(.root, on: files)

            var pinger: Pinger?
            var values: [Duration] = []
            for batch in batches.indices {
                let inserts = pane.inserts
                files.release()
                try await pane.wait { pane.inserts > inserts }
                if batch < 9 { continue }
                if batch == 9 {
                    pane.scroll(to: pane.table.numberOfRows / 2)
                    pinger = Pinger.start()
                    continue
                }
                let rows = pane.table.numberOfRows
                let top = pane.topRow
                let inserted = pane.lastInserted
                #expect(inserted.count == 1_000)
                #expect(inserted.rangeView.count >= 100)
                #expect(inserted.first! < top)
                #expect(!pane.isAtTop)
                samples.append((rows, pane.lastApply, pane.lastRelease, pane.lastCPU))
                values.append(pane.lastApply + pane.lastRelease)
                if top < rows / 10 || top > rows * 9 / 10 {
                    pane.scroll(to: rows / 2)
                }
            }
            blocks.append(await pinger!.stop())
            files.release()
            try await pane.wait { pane.state == .loaded }
            medians.append(Self.median(values))
        }
        let values = samples.map { $0.apply + $0.release }
        report("batch.runMedian", medians)
        report("batch.value", values)
        report("batch.apply", samples.map(\.apply))
        report("batch.release", samples.map(\.release))
        report("batch.apply.cpu", samples.map(\.cpu))
        report("batch.block", blocks)
        let bySize = Dictionary(grouping: samples) { ($0.size - 1) / 10_000 * 10_000 + 10_000 }
        for (size, samples) in bySize.sorted(by: { $0.key < $1.key }) {
            report("batch.value.upTo\(size)", samples.map { $0.apply + $0.release })
        }
        reportProcess("batch")
        if Self.isStrict {
            #expect(Self.p95(values) <= .milliseconds(33))
            #expect(values.max()! <= .milliseconds(50))
        }
    }

    // MARK: 3. Old arrays

    @Test("The main-actor cost of releasing the arrays of an old snapshot", .timeLimit(.minutes(10)))
    func releasingOldArrays() async {
        for size in [10_000, 50_000, Self.count] {
            var model: [Duration] = []
            var view: [Duration] = []
            var unshared: [Duration] = []
            for _ in 0..<Self.runs {
                // After a batch: the new snapshot holds the same entries. The worker drops the old contents while the
                // view still holds the rows, so that only the sort keys and values go; the view drops the rows later.
                let all = Self.entries(size)
                var old: ListingContents? = await ListingContents().appending(Array(all.dropLast(1_000))).contents
                var rows: ListingRows? = old!.rows
                let new = await old!.appending(Array(all.suffix(1_000))).contents
                model.append(ContinuousClock().measure { old = nil })
                view.append(ContinuousClock().measure { rows = nil })
                withExtendedLifetime(new) {}

                // After a refresh or for another folder: nothing else holds the old entries.
                var only: ListingContents? = await ListingContents().appending(Self.entries(size)).contents
                unshared.append(ContinuousClock().measure { only = nil })
                _ = only
                _ = old
                _ = rows
            }
            report("release.batch.sortKeys.\(size)", model)
            report("release.batch.rows.\(size)", view)
            report("release.newListing.\(size)", unshared)
        }
        reportProcess("release")
    }

    // MARK: 4. Content types

    /// Extensions that macOS declares a type for.
    private static let knownExtensions = """
        txt rtf rtfd html htm xml json yaml yml csv tsv md pdf ps eps jpg jpeg png gif tif tiff bmp heic heif webp \
        svg ico icns psd ai raw dng cr2 nef arw orf mp3 m4a aac aiff aif wav flac caf mid midi mp4 m4v mov avi mpg \
        mpeg 3gp 3g2 mkv webm ts m2ts zip gz bz2 xz tar tgz 7z rar dmg iso pkg app bundle framework plugin kext doc \
        docx xls xlsx ppt pptx odt ods odp pages numbers key c h m mm cpp cc cxx hpp swift java class jar py rb pl \
        php js mjs css sh zsh bash csh command scpt applescript plist strings entitlements xcodeproj xcworkspace nib \
        xib storyboard o a dylib so exe dll bin dat log ics vcf vcard eml emlx webarchive webloc fileloc inetloc url \
        ttf otf ttc dfont woff woff2 epub ibooks usdz usd obj stl abc dae scn reality mobileconfig p12 cer crt pem \
        der asc sql db sqlite tex bib rst
        """.split(separator: " ").prefix(150).map(String.init)

    @Test("Scrolling once through 300 content types that no cache has blocks at most 100 ms", .timeLimit(.minutes(10)))
    func contentTypes() async throws {
        var blocks: [Pinger.Block] = []
        var firstLoads: [Duration] = []
        var steps: [Duration] = []
        var perType: [Duration] = []
        var unknownCount = 0
        for run in 0..<Self.runs {
            let extensions = Self.knownExtensions + (0..<150).map { "cfm\(run)x\($0)" }
            var generator = SeededGenerator(seed: 4)
            let entries = extensions.shuffled(using: &generator).enumerated().map { index, pathExtension in
                Self.entry("item \(1_000 + index).\(pathExtension)")
            }
            let pane = MeasuredPane(clock: NoWaitClock())
            defer { pane.close() }
            let files = ListingFileSystem(InMemoryFileSystem(), batches: [entries])

            try await pane.settle()
            let pinger = Pinger.start()
            pane.tab.listing.list(.root, on: files)
            files.release()
            try await pane.wait { pane.inserts == 1 }
            let firstLoad = pane.lastApply
            firstLoads.append(firstLoad)
            files.release()
            try await pane.wait { pane.state == .loaded }

            let page = max(1, pane.table.rows(in: pane.table.visibleRect).length - 1)
            func scrollThrough() async throws -> [Duration] {
                var times: [Duration] = []
                for row in stride(from: 0, to: entries.count, by: page) {
                    times.append(ContinuousClock().measure { pane.scroll(to: row) })
                    try await Task.sleep(for: .milliseconds(2))
                }
                return times
            }
            let cold = try await scrollThrough()
            blocks.append(await pinger.stop())
            let warm = try await scrollThrough()
            steps += cold
            let difference = firstLoad + cold.reduce(.zero, +) - warm.reduce(.zero, +) - Self.median(warm)
            perType.append(difference / extensions.count)
            if run == 0 {
                unknownCount = extensions.count { UTType(filenameExtension: $0)?.isDynamic != false }
                print(
                    "Perf_App_PaneLoad: types.coldRun block \(Self.ms(blocks[0].wall)), first screen "
                        + "\(Self.ms(firstLoad)), longest step \(Self.ms(cold.max()!)), warm longest step "
                        + "\(Self.ms(warm.max()!)), per new type \(Self.ms(perType[0])), \(page) rows a step, "
                        + "\(unknownCount) of \(extensions.count) extensions unknown")
            }
        }
        report("types.block", blocks)
        report("types.firstScreen", firstLoads)
        report("types.step", steps)
        report("types.perNewType", perType)
        reportProcess("types")
        if Self.isStrict {
            #expect(blocks.map(\.wall).max()! <= .milliseconds(100))
        }
    }

    // MARK: 5. Resizing

    @Test("A resize of the window with 100,000 rows takes at most 100 ms", .timeLimit(.minutes(10)))
    func windowResize() async throws {
        let pane = MeasuredPane(clock: NoWaitClock())
        defer { pane.close() }
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [Self.entries(Self.count)])
        pane.tab.listing.list(.root, on: files)
        files.release(2)
        try await pane.wait(seconds: 60) { pane.state == .loaded }
        pane.scroll(to: Self.count / 2)

        let sizes: [(Double, Double)] = [
            (1_400, 900), (1_000, 700), (1_275, 776), (800, 500), (1_600, 1_100), (700, 780), (1_280, 400),
            (1_280, 1_200), (900, 900), (1_280, 780),
        ]
        var times: [Duration] = []
        var medians: [Duration] = []
        try await pane.settle()
        let pinger = Pinger.start()
        for _ in 0..<Self.runs {
            var run: [Duration] = []
            for (width, height) in sizes {
                let frame = NSRect(origin: pane.window.frame.origin, size: NSSize(width: width, height: height))
                run.append(
                    ContinuousClock().measure {
                        pane.window.setFrame(frame, display: true)
                        pane.draw()
                    })
                #expect(pane.window.frame == frame)
                #expect(pane.table.enclosingScrollView?.frame.size == frame.size)
                try await Task.sleep(for: .milliseconds(5))
            }
            times += run
            medians.append(Self.median(run))
        }
        let block = await pinger.stop()
        report("resize.runMedian", medians)
        report("resize.step", times)
        report("resize.block", [block])
        reportProcess("resize")
        if Self.isStrict {
            #expect(times.max()! <= .milliseconds(100))
        }
    }

    // MARK: 6. Icons of local files

    @Test("Apps, whose icons are all different, block at most 100 ms", .timeLimit(.minutes(10)))
    func appIcons() async throws {
        let folder = URL(filePath: "/System/Applications")
        let location = Location(fileSystem: .local, path: try Self.path(folder))
        var blocks: [Pinger.Block] = []
        // The system keeps the icons that it has decoded, for each size, so only the first run ever at a size is cold.
        for textSize in [10, 11, 12, 15, 16] {
            let icons = LocalIcons()
            let pane = MeasuredPane(at: location, clock: ContinuousClock(), icons: icons, textSize: textSize)
            defer { pane.close() }
            try await pane.settle()
            let pinger = Pinger.start()
            pane.tab.listing.list(location.path, on: LocalFS())
            try await pane.wait { pane.state == .loaded }
            let rows = pane.tab.listing.rows
            let page = max(1, pane.table.rows(in: pane.table.visibleRect).length - 1)
            for row in stride(from: 0, to: rows.order.count, by: page) {
                pane.scroll(to: row)
                let visible = Range(pane.table.rows(in: pane.table.visibleRect))!
                try await pane.wait {
                    visible.allSatisfy { icons.cached(for: rows.entries[Int(rows.order[$0])]) != nil }
                }
                pane.draw()
            }
            let block = await pinger.stop()
            print("Perf_App_PaneLoad: icons.block at text size \(textSize) \(Self.ms(block.wall))")
            blocks.append(block)
        }
        report("icons.block", blocks)
        reportProcess("icons")
        if Self.isStrict {
            #expect(blocks.map(\.wall).max()! <= .milliseconds(100))
        }
    }

    // MARK: 7. Select All

    @Test("Select All on 100,000 rows takes at most 50 ms", .timeLimit(.minutes(10)))
    func selectAll() async throws {
        let pane = MeasuredPane(clock: NoWaitClock())
        defer { pane.close() }
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [Self.entries(Self.count)])
        pane.tab.listing.list(.root, on: files)
        files.release(2)
        try await pane.wait(seconds: 60) { pane.state == .loaded }
        try await pane.settle()
        var times: [Duration] = []
        var cpuTimes: [Duration] = []
        for _ in 0..<(2 * Self.runs) {
            let cpu = MeasuredPane.cpuTime()
            times.append(
                ContinuousClock().measure {
                    pane.table.selectAll(nil)
                    pane.draw()
                })
            cpuTimes.append(MeasuredPane.cpuTime() - cpu)
            #expect(pane.tab.selection.names.count == Self.count)
            pane.table.deselectAll(nil)
            #expect(pane.tab.selection.names.isEmpty)
            try await pane.settle()
        }
        report("selectAll", times)
        report("selectAll.cpu", cpuTimes)
        reportProcess("selectAll")
        if Self.isStrict {
            #expect(times.max()! <= .milliseconds(50))
        }
    }

    // MARK: Data

    private static func entry(_ name: String, kind: Entry.Kind = .file, number: Int = 0) -> Entry {
        let modified = Timestamp(
            seconds: 1_700_000_000 + Int64(number) * 977, nanoseconds: 0, precision: .second, zoneKnown: true)
        return Entry(
            name: FileName(raw: Data(name.utf8)), kind: kind, size: UInt64(number) * 4_099, modified: modified,
            isHidden: false, backendSpecific: [:])
    }

    /// Unique names in an order that has nothing to do with the display order, some folders among them. They are longer
    /// than the 15 bytes that a string keeps inline, so that releasing them costs what real names cost.
    private static func entries(_ count: Int) -> [Entry] {
        var generator = SeededGenerator(seed: 13)
        return Array(0..<count).shuffled(using: &generator).map { number in
            entry("Holiday photo \(number).jpg", kind: number % 20 == 0 ? .directory : .file, number: number)
        }
    }

    private static func makeLargeFolder(_ folder: URL, count: Int) throws {
        let repository = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = Process()
        script.executableURL = repository.appending(path: "scripts/make-large-folder")
        script.arguments = [folder.path(percentEncoded: false), String(count)]
        try script.run()
        script.waitUntilExit()
        try #require(script.terminationStatus == 0)
    }

    /// Without symbolic links, which `URL` leaves in the path of a temporary directory.
    private static func path(_ folder: URL) throws -> VFSPath {
        let resolved = try #require(realpath(folder.path(percentEncoded: false), nil))
        defer { free(resolved) }
        return try VFSPath(
            components: String(cString: resolved).split(separator: "/").map { FileName(raw: Data($0.utf8)) })
    }

    // MARK: Values

    private static func median(_ values: [Duration]) -> Duration {
        values.sorted()[values.count / 2]
    }

    private static func p95(_ values: [Duration]) -> Duration {
        values.sorted()[(values.count * 95 + 99) / 100 - 1]
    }

    private static func ms(_ duration: Duration) -> String {
        String(format: "%.2f ms", duration / .milliseconds(1))
    }

    private func report(_ name: String, _ values: [Duration]) {
        print(
            "Perf_App_PaneLoad: \(name) median \(Self.ms(Self.median(values))), p95 \(Self.ms(Self.p95(values))), "
                + "max \(Self.ms(values.max()!)), n \(values.count)")
    }

    private func report(_ name: String, _ blocks: [Pinger.Block]) {
        report(name, blocks.map(\.wall))
        report(name + ".cpu", blocks.map(\.cpu))
    }

    /// The load average of the Mac and the peak memory of this process so far.
    private func reportProcess(_ name: String) {
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        print(
            "Perf_App_PaneLoad: \(name) load average \(load.map { String(format: "%.1f", $0) }.joined(separator: " ")), "
                + "peak memory \(info.ledger_phys_footprint_peak / 1_000_000) MB")
    }
}

/// A list view in an off-screen window that follows a real `ListingModel` and keeps the intervals of its updates. It
/// keeps no update and no rows, so that the view holds the last reference to them.
@MainActor
private final class MeasuredPane {
    let tab: TabModel
    let table = NSTableView()
    let window: OffscreenWindow
    private let controller: ListViewController

    private(set) var state = ListingState.idle
    private(set) var inserts = 0
    private(set) var lastInserted = IndexSet()
    private(set) var lastApply = Duration.zero
    private(set) var lastRelease = Duration.zero
    private(set) var applies: [Duration] = []
    /// The CPU time of the main thread from the end of the last "release" to the end of its "apply". The difference to
    /// the wall time is time in which the thread waited, mostly for a core.
    private(set) var lastCPU = Duration.zero
    private var cpuAtRelease = Duration.zero

    init(
        at location: Location = Location(fileSystem: .local, path: .root), clock: any Clock<Duration>,
        icons: LocalIcons = LocalIcons { _ in nil }, textSize: Int = 13
    ) {
        tab = TabModel(location: location, listing: ListingModel(clock: clock))
        let model = WindowModel(
            first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: location)))
        model.listTextSize = textSize
        controller = ListViewController(tab: tab, window: model, table: table, icons: icons)
        window = OffscreenWindow(
            showing: controller, size: NSSize(width: 1_280, height: 780), deadline: .seconds(240))
        controller.didApply = { [weak self] update in
            guard let self else { return }
            draw()
            state = update.state
            if case .inserted(let inserted) = update.change {
                inserts += 1
                lastInserted = inserted
            }
        }
        controller.didMeasure = { [weak self] interval, duration in
            guard let self else { return }
            if "\(interval)" == "release" {
                lastRelease = duration
                cpuAtRelease = Self.cpuTime()
            } else {
                lastCPU = Self.cpuTime() - cpuAtRelease
                lastApply = duration
                applies.append(duration)
            }
        }
    }

    func close() {
        window.close()
    }

    /// Time for what the new window has put off, which is not part of any measurement.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    static func cpuTime() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
    }

    /// Lays out, draws and commits what is pending.
    func draw() {
        window.update()
        CATransaction.flush()
    }

    /// The measurements would mean nothing if a window outside the screen drew nothing.
    func expectDrawn() {
        let row = topRow
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false)
        #expect(cell?.layer?.contents != nil)
        #expect(cell?.layer?.needsDisplay() == false)
    }

    // MARK: Listing

    func wait(
        seconds: Int = 30, at location: SourceLocation = #_sourceLocation, until condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "The condition was not met in time", sourceLocation: location)
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    // MARK: Scrolling

    private var clip: NSClipView { table.enclosingScrollView!.contentView }
    private var top: CGFloat { clip.bounds.minY + clip.contentInsets.top }
    var isAtTop: Bool { top < 0.5 }

    /// The first row below the header.
    var topRow: Int {
        table.rows(in: NSRect(x: 0, y: top, width: 1, height: 40)).location
    }

    func scroll(to row: Int) {
        scroll(toY: table.rect(ofRow: row).minY - clip.contentInsets.top)
    }

    func scroll(by distance: CGFloat) {
        scroll(toY: clip.bounds.minY + distance)
    }

    private func scroll(toY y: CGFloat) {
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin)
        table.enclosingScrollView!.reflectScrolledClipView(clip)
        draw()
    }
}

/// The longest time in which the main queue did not get to a block, measured from a thread of its own, and the CPU time
/// that the main thread spent in it. The rest of a block is time that the main thread waited for a core or for a lock.
private final class Pinger: Sendable {
    struct Block {
        var wall = Duration.zero
        var cpu = Duration.zero
    }

    private struct State {
        var longest = Block()
        var isStopped = false
    }

    private let state = Mutex(State())
    private let mainThread: thread_t

    private init(mainThread: thread_t) {
        self.mainThread = mainThread
    }

    @MainActor static func start() -> Pinger {
        let pinger = Pinger(mainThread: pthread_mach_thread_np(pthread_self()))
        Thread.detachNewThread { pinger.run() }
        return pinger
    }

    /// The pause lets the ping that waits for the block just ended come through.
    func stop() async -> Block {
        try? await Task.sleep(for: .milliseconds(20))
        return state.withLock { state in
            state.isStopped = true
            return state.longest
        }
    }

    private func run() {
        let answered = DispatchSemaphore(value: 0)
        while !state.withLock({ $0.isStopped }) {
            let sent = ContinuousClock.now
            let spent = cpuTime()
            DispatchQueue.main.async {
                let block = Block(wall: ContinuousClock.now - sent, cpu: self.cpuTime() - spent)
                self.state.withLock { state in
                    if !state.isStopped, block.wall > state.longest.wall { state.longest = block }
                }
                answered.signal()
            }
            answered.wait()
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    private func cpuTime() -> Duration {
        var info = thread_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        return .seconds(info.user_time.seconds + info.system_time.seconds)
            + .microseconds(info.user_time.microseconds + info.system_time.microseconds)
    }
}

/// A clock that does not wait: the listing applies every batch as soon as it has read it.
private struct NoWaitClock: Clock {
    var now: ContinuousClock.Instant { .now }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {}
}
