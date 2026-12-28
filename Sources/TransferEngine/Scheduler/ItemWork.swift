import Foundation
import VFS

/// How the queue and the function that performs an item talk while it runs. One per run.
package final class RunControl: Sendable {
    /// Pause keeps the partial data, cancel deletes it.
    package enum Stop: Sendable, Equatable { case pause, cancel }

    private struct State {
        var stop: Stop?
        var isHolding = false
        var hasHeld = false
        var bytesDone: UInt64 = 0
    }

    private let speedLimit: SpeedLimit?
    private let onHold: (@Sendable () -> Void)?
    /// Guards `state`, and is signalled when a hold ends.
    private let condition = NSCondition()
    nonisolated(unsafe) private var state = State()

    /// `onHold` is called on the holding thread, outside the lock, each time the performer starts to hold in place.
    /// Without it the run cannot hold.
    package init(speedLimit: SpeedLimit?, onHold: (@Sendable () -> Void)? = nil) {
        self.speedLimit = speedLimit
        self.onHold = onHold
    }

    package var stop: Stop? { condition.withLock { state.stop } }

    /// Cancel replaces pause, never the other way round.
    package func request(_ stop: Stop) {
        condition.withLock {
            guard state.stop != .cancel else { return }
            state.stop = stop
            if stop == .cancel { endHold() }
        }
    }

    /// Takes back a pause and wakes a holder. Does nothing after a cancel.
    package func resume() {
        condition.withLock {
            guard state.stop == .pause else { return }
            state.stop = nil
            endHold()
        }
    }

    /// True from before `onHold` is called until the holder is woken.
    package var isHolding: Bool { condition.withLock { state.isHolding } }

    /// Held at least once. The run then ends after its current item.
    package var hasHeld: Bool { condition.withLock { state.hasHeld } }

    /// Of the current item. Set by the performer.
    package var bytesDone: UInt64 {
        get { condition.withLock { state.bytesDone } }
        set { condition.withLock { state.bytesDone = newValue } }
    }

    /// The chunk boundary: call before each chunk write. Throws `CancellationError` if a stop was requested or the
    /// task is cancelled, within 1 s also while it waits for the speed limit.
    package func willWrite(_ count: Int) async throws {
        try throwIfStopped()
        try await speedLimit?.take(count, check: throwIfStopped)
    }

    /// For a copy that cannot continue after it has ended (local to local): blocks the calling thread while a pause
    /// is requested, until resume or cancel. Returns at once without a pause, and for a run that has a connection.
    ///
    /// Only for a synchronous callback on a thread of its own, such as the `copyfile` progress callback; never on the
    /// shared concurrency pool. Cancelling the task alone does not end a hold: `request(.cancel)` does, after which
    /// the callback sees the cancelled task.
    package func holdWhilePaused() {
        guard let onHold else { return }
        let holds = condition.withLock {
            guard state.stop == .pause else { return false }
            state.isHolding = true
            state.hasHeld = true
            return true
        }
        guard holds else { return }
        onHold()
        condition.withLock {
            // Not `stop`: after a resume and a new pause the performer holds again, so that `onHold` is called again.
            while state.isHolding { condition.wait() }
        }
    }

    /// Call with the lock held.
    private func endHold() {
        state.isHolding = false
        condition.broadcast()
    }

    private func throwIfStopped() throws {
        if stop != nil { throw CancellationError() }
        try Task.checkCancellation()
    }
}

/// One phase of one item, with what is needed to perform it.
package struct ItemWork: Sendable {
    /// `finish` is for a directory whose children are all terminal.
    package enum Phase: Sendable, Equatable { case start, finish }

    package let item: TransferItem
    package let phase: Phase
    package let source: (any FileSystem)?
    package let destination: (any FileSystem)?
    package let control: RunControl

    package init(
        item: TransferItem, phase: Phase, source: (any FileSystem)?, destination: (any FileSystem)?,
        control: RunControl
    ) {
        self.item = item
        self.phase = phase
        self.source = source
        self.destination = destination
        self.control = control
    }
}

/// Performs one phase of one item (M2-T13). Returns when it is done; throws the error it fails with.
package typealias PerformItem = @Sendable (ItemWork) async throws -> Void
