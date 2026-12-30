import EngineProtocol
import Foundation

/// What every command of a queue that has ended in order throws.
package struct QueueHasShutDown: Error, Equatable {
    package init() {}
}

/// The orderly end of the queue, and whether it has anything to do (transfers.md section 16).
extension TransferQueue {
    /// Something runs, is listed, is cleaned up or waits for another attempt by itself. Not: jobs that are paused, that
    /// wait for the user or for a connection.
    package var isWorking: Bool {
        active.values.contains { record in
            let state = record.job.job.state
            // What a job that has ended still has is stopping or cleans up, a held run too.
            if state.isTerminal { return record.task != nil }
            // A held run does nothing: its job is paused, or others have the slots.
            if record.runs.contains(where: { !$0.isHeld }) || record.cleanUp != nil || record.markerSweep != nil {
                return true
            }
            // A lister without room goes on when items have ended, and those are looked at by themselves.
            if record.lister != nil, record.expansion?.isWaitingForRoom != true { return true }
            return !record.deadlines.isEmpty && state != .paused && state != .waitingForConnection
        }
    }

    /// Nothing new starts, and no `queueProblem` is sent.
    var isEnding: Bool { ending != nil }

    /// Pauses what runs, waits for it, and then marks the clean end and closes the journal. The states of the jobs
    /// stay, so the next opening applies the setting for interrupted transfers. False if something did not stop in time
    /// or the journal refused: then no clean end is marked. Either way the queue is over: every command throws, no
    /// `queueProblem` is sent, and `waitUntilStopped()` may be called before the next `open`. A second call does nothing
    /// but return the same, when the first one does.
    package func endInOrder(removingCompleted: Bool = false) async -> Bool {
        if let ending { return await ending.value }
        guard haltError == nil else { return false }
        // A task of its own, because that of the caller can be cancelled.
        let task = Task { await self.end(removingCompleted: removingCompleted) }
        ending = task
        return await task.value
    }

    private func end(removingCompleted: Bool) async -> Bool {
        for record in active.values {
            record.lister?.cancel()
            for run in record.runs {
                // A copy that holds never returns from a pause. Its next run starts from zero.
                if run.control.isHolding { stop(run) } else { pause(run) }
            }
        }
        let (results, result) = AsyncStream.makeStream(of: Bool.self)
        // No task is awaited here, because one that ignores its cancellation may never return.
        Task {
            // Each task takes itself away before it ends.
            while let task = self.active.values.lazy.compactMap(\.task).first { await task.value }
            // In one step with the last look at the tasks: a command can still start the sweep of a marker.
            result.yield(self.markEnd(removingCompleted: removingCompleted))
        }
        let limit = Task {
            // After 1 s `pause` cancels the task of a run. That has 1 s more.
            do { try await self.clock.sleep(.seconds(2)) } catch { return }
            if Task.isCancelled { return }
            if self.haltError == nil { self.stopEverything(with: QueueHasShutDown()) }
            result.yield(false)
        }
        defer { limit.cancel() }
        for await hasEnded in results { return hasEnded }
        return false
    }

    /// Nothing runs any more. False if the queue has halted, or was given up because this took too long.
    private func markEnd(removingCompleted: Bool) -> Bool {
        guard haltError == nil else { return false }
        do {
            if removingCompleted { try removeCompleted(endedBefore: .distantFuture) }
            try journal.markCleanShutdown()
        } catch {
            halt(error)
            return false
        }
        stopEverything(with: QueueHasShutDown())
        journal.close()
        return true
    }
}
