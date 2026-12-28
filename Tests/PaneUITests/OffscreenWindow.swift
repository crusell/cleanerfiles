import AppKit
import Synchronization

/// A borderless window outside every screen for views that need one. It never becomes key or main and never activates
/// the process.
///
/// Every test that opens one closes it with `close()`, also when it fails: a table with 100,000 rows that lost its clip
/// view some other way ran away to 9.4 GB in spike S14.
@MainActor
final class OffscreenWindow: NSWindow {
    private let watched: Watchdog.ID

    /// `deadline`: the process ends when the window is still open after this time.
    init(
        showing controller: NSViewController, size: NSSize = NSSize(width: 700, height: 500),
        deadline: Duration = .seconds(120)
    ) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        watched = Watchdog.watch(for: deadline)
        super.init(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), styleMask: .borderless,
            backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.transient, .ignoresCycle]
        contentViewController = controller
        setContentSize(size)
        orderBack(nil)
        update()
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Answers for every type, as a window with a text service would.
    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        self
    }

    /// Lays out and draws what is pending, as the next pass of a run loop would.
    override func update() {
        super.update()
        contentView?.layoutSubtreeIfNeeded()
        displayIfNeeded()
    }

    /// Empties the tables before their views go.
    override func close() {
        for table in contentView.map(Self.tables) ?? [] {
            table.delegate = nil
            table.dataSource = nil
            table.reloadData()
            table.tile()
        }
        contentViewController = nil
        contentView = nil
        super.close()
        Watchdog.stopWatching(watched)
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        view.subviews.flatMap(tables) + [view as? NSTableView].compactMap { $0 }
    }
}

/// Ends the process when it uses too much memory or a window stays open too long. A busy main thread cannot stop itself,
/// and the time limit of Swift Testing only cancels a task.
enum Watchdog {
    typealias ID = Int

    private struct State {
        var lastID = 0
        var deadlines: [ID: ContinuousClock.Instant] = [:]
        var isRunning = false
    }

    private static let memoryLimit: UInt64 = 1_500_000_000
    private static let state = Mutex(State())

    static func watch(for duration: Duration) -> ID {
        let (id, isRunning) = state.withLock { state in
            state.lastID += 1
            state.deadlines[state.lastID] = .now + duration
            defer { state.isRunning = true }
            return (state.lastID, state.isRunning)
        }
        if !isRunning {
            Thread.detachNewThread(run)
        }
        return id
    }

    static func stopWatching(_ id: ID) {
        state.withLock { $0.deadlines[id] = nil }
    }

    private static func run() {
        while true {
            let deadline = state.withLock { state in
                state.isRunning = !state.deadlines.isEmpty
                return state.deadlines.values.min()
            }
            guard let deadline else { return }
            let footprint = memory().phys_footprint
            if footprint > memoryLimit {
                stop("the process uses \(footprint / 1_000_000) MB, more than \(memoryLimit / 1_000_000) MB")
            }
            if ContinuousClock.now > deadline {
                stop("a window is open longer than its deadline")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private static func stop(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("OffscreenWindow watchdog: \(reason)\n".utf8))
        exit(3)
    }

    /// What the kernel knows of the memory of this process.
    static func memory() -> task_vm_info_data_t {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return info
    }
}
