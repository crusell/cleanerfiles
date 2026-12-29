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

    /// `deadline` and `memoryLimit`: the process ends when the window is still open after this time, or when it uses more
    /// bytes than this.
    init(
        showing controller: NSViewController, size: NSSize = NSSize(width: 700, height: 500),
        styleMask: NSWindow.StyleMask = .borderless, deadline: Duration = .seconds(120),
        memoryLimit: UInt64 = 1_500_000_000
    ) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        watched = Watchdog.watch(for: deadline, memoryLimit: memoryLimit)
        super.init(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size), styleMask: styleMask,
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

    static func tables(in view: NSView) -> [NSTableView] {
        view.subviews.flatMap(tables) + [view as? NSTableView].compactMap { $0 }
    }
}

/// The exit code of an exit test that reached its end. Not 0, which a stopped run loop gives, nor the watchdog's 3.
let finished: Int32 = 42

/// Time for the updates that a change of a model has started.
@MainActor func updated() async {
    for _ in 0..<3 {
        await Task {}.value
    }
}

/// Posts `following`, then calls `mouseDown`, which waits for the mouse up among them. Only in an exit test: posting an
/// event stops the run loop that is running, and if that is the one of the test runner, the process ends at its next
/// pass, with exit code 0 and cut-off output. So the click gets a run loop of its own.
@MainActor func click(following: [NSEvent], mouseDown: @escaping @MainActor () -> Void) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
        MainActor.assumeIsolated {
            // No time limit of Swift Testing can end the tracking loop of a mouse down. This window is open for that long
            // only, so that the watchdog ends a hang after its 30 s.
            let empty = NSViewController()
            empty.view = NSView()
            let watched = OffscreenWindow(showing: empty, deadline: .seconds(30))
            defer { watched.close() }
            for event in following {
                NSApplication.shared.postEvent(event, atStart: false)
            }
            mouseDown()
        }
    }
    while CFRunLoopRunInMode(.defaultMode, 0.05, false) == .stopped {}
}

/// Ends the process when it uses too much memory or a window stays open too long. A busy main thread cannot stop itself,
/// and the time limit of Swift Testing only cancels a task.
enum Watchdog {
    typealias ID = Int

    private struct State {
        var lastID = 0
        var limits: [ID: (deadline: ContinuousClock.Instant, memory: UInt64)] = [:]
        var isRunning = false
    }

    private static let state = Mutex(State())

    static func watch(for duration: Duration, memoryLimit: UInt64) -> ID {
        let (id, isRunning) = state.withLock { state in
            state.lastID += 1
            state.limits[state.lastID] = (.now + duration, memoryLimit)
            defer { state.isRunning = true }
            return (state.lastID, state.isRunning)
        }
        if !isRunning {
            Thread.detachNewThread(run)
        }
        return id
    }

    static func stopWatching(_ id: ID) {
        state.withLock { $0.limits[id] = nil }
    }

    private static func run() {
        while true {
            let limits = state.withLock { state in
                state.isRunning = !state.limits.isEmpty
                return state.limits.values.map { $0 }
            }
            guard let deadline = limits.map(\.deadline).min(), let memoryLimit = limits.map(\.memory).min() else {
                return
            }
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
