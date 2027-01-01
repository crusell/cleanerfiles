import AppKit

/// Notices that a drag is over when nobody says so: the view that it was over can have gone, and SwiftUI tells no row that
/// the drag has left. Events come again when the drag is over. No timer, which would poll.
@MainActor package final class DragEndWatch {
    /// Replaced by tests, which must not depend on the buttons that somebody holds down.
    package var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    private var monitor: Any?

    package init() {}

    isolated deinit { stop() }

    /// Calls `ended` with every event after the drag, until `stop`.
    package func start(_ ended: @escaping @MainActor () -> Void) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] event in
            if self?.pressedMouseButtons() == 0 { ended() }
            return event
        }
    }

    package func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
