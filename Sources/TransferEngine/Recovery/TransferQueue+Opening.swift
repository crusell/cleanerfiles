import EngineProtocol
import Foundation

/// Opening the queue with its journal, and the wait for the end of an earlier one (transfers.md sections 14.2 and 14.3).
extension TransferQueue {
    /// Opens the journal in `directory`, sets a damaged one aside and restores the jobs. One with a row that only the
    /// restore finds unreadable is set aside too, or no later start would get past it. Sends `queueProblem` for a journal
    /// that was set aside. If no journal can be opened it sends that too, and throws; it can be called again.
    ///
    /// `systemBootedAt` is when the Mac started, and nil if that is not known. `openingHook` is for tests, and is not
    /// called for the journal that replaces an unreadable one.
    package static func open(
        directory: URL, engineBuild: String, systemBootedAt: Date?, sessions: any SessionProvider,
        settings: EngineSettings, clock: EngineClock, performer: any ItemPerformer,
        retry: RetryPolicy = RetryPolicy(), onJobChange: @escaping @Sendable (Job) -> Void = { _ in },
        onConflict: @escaping @Sendable (Conflict) -> Void = { _ in },
        onEvent: (@Sendable (EngineEvent) -> Void)? = nil, openingHook: sending OpeningHook = { _, _ in }
    ) async throws -> TransferQueue {
        func reportSetAside(_ old: URL) { onEvent?(.queueProblem(.journalReplaced(oldJournal: old.path))) }
        func reportUnavailable(_ error: any Error) {
            onEvent?(.queueProblem(.journalUnavailable(Journal.problem(for: error))))
        }
        func makeQueue(openingHook: sending OpeningHook) throws -> TransferQueue {
            let opened: (journal: Journal, setAside: URL?)
            do {
                opened = try Journal.openOrReplace(
                    directory: directory, engineBuild: engineBuild, systemBootedAt: systemBootedAt,
                    resumesInterruptedTransfers: settings.resumesInterruptedTransfers, now: clock.date,
                    onSetAside: reportSetAside, openingHook: openingHook)
            } catch {
                reportUnavailable(error)
                throw error
            }
            return TransferQueue(
                journal: opened.journal, sessions: sessions, settings: settings, clock: clock, performer: performer,
                retry: retry, onJobChange: onJobChange, onConflict: onConflict, onEvent: onEvent)
        }

        let queue = try makeQueue(openingHook: openingHook)
        do {
            try await queue.restoreForOpening()
            return queue
        } catch {
            // It has halted, and has said so unless the row was unreadable.
            await queue.waitUntilStopped()
            guard case JournalError.unreadable = error else { throw error }
        }

        do {
            reportSetAside(try Journal.setAside(in: directory, at: clock.date()))
        } catch {
            reportUnavailable(error)
            throw error
        }
        // Only once: whatever is wrong with an empty journal, another one would not be better.
        let next = try makeQueue(openingHook: { _, _ in })
        do {
            try await next.restore()
        } catch {
            await next.waitUntilStopped()
            throw error
        }
        return next
    }

    /// `restore`, but an unreadable row is left to the caller to report.
    private func restoreForOpening() throws {
        replacesUnreadableJournal = true
        defer { replacesUnreadableJournal = false }
        try restore()
    }

    /// After a halt or `endInOrder`: returns when no task of this queue can touch a file or the journal any more, and
    /// its connection to the journal is closed. Only then may `open` be called again for the same directory: it may
    /// rename the files.
    ///
    /// The timers are not waited for, and neither is the removal of jobs over the limit. By then they do nothing but
    /// end.
    package func waitUntilStopped() async {
        precondition(haltError != nil, "The queue has not halted")
        // Each task takes itself away before it ends, and after a halt none starts.
        while let task = active.values.lazy.compactMap(\.task).first { await task.value }
        journal.close()
    }
}
