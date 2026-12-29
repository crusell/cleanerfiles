import EngineProtocol
import Foundation

/// Opening the queue with its journal, and the end of one that has halted (transfers.md sections 14.2 and 14.3).
extension TransferQueue {
    /// Opens the journal in `directory`, sets a damaged one aside and restores the jobs. Sends `queueProblem` for a
    /// journal that was replaced. If no journal can be opened it sends that too, and throws; it can be called again.
    ///
    /// `systemBootedAt` is when the Mac started, and nil if that is not known. `openingHook` is for tests.
    package static func open(
        directory: URL, engineBuild: String, systemBootedAt: Date?, sessions: any SessionProvider,
        settings: EngineSettings, clock: EngineClock, performer: any ItemPerformer,
        retry: RetryPolicy = RetryPolicy(), onJobChange: @escaping @Sendable (Job) -> Void = { _ in },
        onConflict: @escaping @Sendable (Conflict) -> Void = { _ in },
        onEvent: (@Sendable (EngineEvent) -> Void)? = nil, openingHook: sending OpeningHook = { _, _ in }
    ) async throws -> TransferQueue {
        let opened: (journal: Journal, setAside: URL?)
        do {
            opened = try Journal.openOrReplace(
                directory: directory, engineBuild: engineBuild, systemBootedAt: systemBootedAt,
                resumesInterruptedTransfers: settings.resumesInterruptedTransfers, now: clock.date,
                openingHook: openingHook)
        } catch {
            onEvent?(.queueProblem(.journalUnavailable(Journal.problem(for: error))))
            throw error
        }
        if let old = opened.setAside { onEvent?(.queueProblem(.journalReplaced(oldJournal: old.path))) }
        let queue = TransferQueue(
            journal: opened.journal, sessions: sessions, settings: settings, clock: clock, performer: performer,
            retry: retry, onJobChange: onJobChange, onConflict: onConflict, onEvent: onEvent)
        do {
            try await queue.restore()
        } catch {
            // It has halted, and has said so.
            await queue.waitUntilStopped()
            throw error
        }
        return queue
    }

    /// After a halt: returns when no task of this queue can touch a file or the journal any more, and its connection to
    /// the journal is closed. Only then may `open` be called again for the same directory: it may rename the files.
    ///
    /// The timers are not waited for, and neither is the removal of jobs over the limit. After a halt they do nothing
    /// but end.
    package func waitUntilStopped() async {
        precondition(haltError != nil, "The queue has not halted")
        // Each task takes itself away before it ends, and after a halt none starts.
        while let task = active.values.lazy.compactMap(\.task).first { await task.value }
        journal.close()
    }
}
