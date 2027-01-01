import EngineProtocol
import Foundation
import Observation
import VFS

/// Undo and redo of what a window has done (transfers.md section 17). It learns of a job only from the queue, so it does
/// not matter what has submitted it, as long as that named the window. Both directions submit ordinary jobs.
@MainActor @Observable public final class UndoModel {
    /// nil when there is nothing to undo.
    public private(set) var undo: UndoOffer?
    public private(set) var redo: UndoOffer?

    /// Apart from that of the `NSWindow`, which the text fields use.
    @ObservationIgnored private let manager = UndoManager()
    private nonisolated static let stepKey = UndoManager.UserInfoKey(rawValue: "step")
    /// A job that did, or does again, what a step is about. It can end again after Retry.
    private struct Known {
        /// As long as the manager has it.
        weak var step: UndoStep?
        /// The items that a step was told of.
        var items: Set<JobItemID>
    }
    @ObservationIgnored private var known: [JobID: Known] = [:]
    /// A job that undoes what another did. It too can end again after Retry.
    private struct Reverse {
        weak var step: UndoStep?
        let original: JobID
    }
    @ObservationIgnored private var reverses: [JobID: Reverse] = [:]

    /// An undo or redo that has not ended.
    private struct Run {
        let step: UndoStep
        let direction: UndoDirection
        /// Those that have not ended.
        var jobs: [JobID] = []
        var isSubmitted = false
        /// Without this a job whose row is still to come would count as removed.
        var hadRow: Set<JobID> = []
        /// Of the jobs that have ended.
        var items: [JobItem] = []
        /// Why one of them was not accepted, or could do nothing.
        var error: VFSError?
        /// Nobody knows what one of them has done.
        var isLost = false
    }
    private var run: Run?
    /// Until the last undo or redo has ended, there is no other.
    public var isUnderWay: Bool { run != nil }

    /// Jobs whose end has been seen.
    @ObservationIgnored private var ended: Set<JobID> = []
    /// Those of them that are still to be dealt with, in this order.
    @ObservationIgnored private var waiting: [JobID] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var check: Task<Void, Never>?

    @ObservationIgnored private let window: WindowID
    @ObservationIgnored private let transfers: TransferQueueModel?
    @ObservationIgnored var onPrompt: ((FileCommandPrompt.Kind) -> Void)?
    /// For tests.
    @ObservationIgnored var findObstacle: @Sendable (UndoNeeds) async -> UndoObstacle? = {
        await $0.obstacle()
    }

    init(window: WindowID, transfers: TransferQueueModel?) {
        self.window = window
        self.transfers = transfers
        manager.levelsOfUndo = 20
        manager.groupsByEvent = false
        transfers?.observe(self) { [weak self] in self?.queueChanged($0) }
    }

    public func offer(_ direction: UndoDirection) -> UndoOffer? { direction == .undo ? undo : redo }

    // MARK: - Commands

    /// `WindowModel.state(of:)` has said that it is possible, as far as was known.
    func perform(_ direction: UndoDirection) {
        guard let transfers, run == nil, let step = step(direction) else { return }
        run = Run(step: step, direction: direction)
        Task {
            if let obstacle = await findObstacle(step.needs(direction)) {
                step.obstacle = obstacle
                run = nil
                update()
                onPrompt?(.cannotUndo(direction, obstacle))
            } else {
                for spec in step.specs(direction) {
                    do {
                        let job = try await transfers.submit(spec, from: window)
                        if direction == .undo { reverses[job] = Reverse(step: step, original: step.job) }
                        run?.jobs.append(job)
                        // It can end, and its row be removed, before the next is accepted.
                        work()
                    } catch {
                        run?.error = TransferQueueModel.vfsError(error)
                        break
                    }
                }
                run?.isSubmitted = true
            }
            work()
        }
    }

    /// The window was closed.
    func clear() {
        manager.removeAllActions()
        update()
    }

    // MARK: - The queue

    private func queueChanged(_ change: TransferChange) {
        guard let transfers else { return }
        switch change {
        case .jobs(let ids):
            var new: [Job] = []
            for id in ids {
                guard let job = transfers.job(id)?.job else { continue }
                if !job.state.isTerminal {
                    ended.remove(id)
                } else if ended.insert(id).inserted {
                    new.append(job)
                }
            }
            waiting += new.sorted { $0.finishedAt ?? .distantPast < $1.finishedAt ?? .distantPast }.map(\.id)
            // Any job can take away what the next step needs, or bring it back.
            if !new.isEmpty { checkObstacles() }
        case .structure: break
        case .items, .problem: return
        }
        work()
    }

    /// One after the other, so that the steps are in the order in which the jobs ended.
    private func work() {
        // Progress comes often, and mostly there is nothing to do.
        guard worker == nil, run != nil || !waiting.isEmpty else { return }
        worker = Task {
            while await dealWithNext() {}
            worker = nil
        }
    }

    /// While an undo or redo runs, other jobs wait: what they did comes after it. Returns whether there was something.
    private func dealWithNext() async -> Bool {
        guard let transfers else { return false }
        if let run { return await follow(run, transfers) }
        guard let id = waiting.first else { return false }
        // Whose job it is may still become known, and the observers are told.
        if transfers.origin(of: id) == nil, transfers.isSubmitting { return false }
        waiting.removeFirst()
        guard transfers.origin(of: id) == window, let job = transfers.job(id)?.job,
            let kind = UndoStep.kind(of: job.spec.operation), let items = try? await items(of: id, transfers)
        else { return true }
        guard run == nil else {
            // The user was faster.
            waiting.insert(id, at: 0)
            return true
        }
        if job.spec.origin == .undo {
            if let reverse = reverses[id], let step = reverse.step, step.side == .undo, step.job == reverse.original {
                takeBack(items, step)
            }
        } else {
            register(job, kind, items)
        }
        update()
        return true
    }

    /// What the job has done since it last ended.
    private func register(_ job: Job, _ kind: UndoOffer.Kind, _ items: [JobItem]) {
        let old = known[job.id]
        let new = items.filter { $0.state == .done && old?.items.contains($0.id) != true }
        let changes = UndoStep.changes(job.spec.operation, new)
        var step = old?.step
        if !changes.isEmpty {
            if let step, step.side == .undo, step.job == job.id {
                step.add(changes)
            } else {
                let next = UndoStep(job, kind, changes)
                // This also clears what could be redone.
                manager.beginUndoGrouping()
                register(next)
                manager.endUndoGrouping()
                step = next
            }
        }
        known[job.id] = Known(step: step, items: (old?.items ?? []).union(new.map(\.id)))
    }

    /// Once more if the connection was lost, as the engine comes back.
    private func items(of job: JobID, _ transfers: TransferQueueModel) async throws -> [JobItem] {
        do {
            return try await transfers.allItems(of: job)
        } catch  where TransferQueueModel.vfsError(error) == .connectionLost {
            await transfers.load()
            return try await transfers.allItems(of: job)
        }
    }

    /// Takes the items of each job as soon as it has ended, because the user can remove its row.
    private func follow(_ run: Run, _ transfers: TransferQueueModel) async -> Bool {
        for id in run.jobs {
            let row = transfers.job(id)?.job
            if row != nil { self.run?.hadRow.insert(id) }
            guard row.map(\.state.isTerminal) ?? run.hadRow.contains(id) else { continue }
            if row != nil, let new = try? await items(of: id, transfers) {
                self.run?.items += new
                if run.error == nil { self.run?.error = row?.summary?.frequentErrors.first?.error }
            } else {
                self.run?.isLost = true
            }
            self.run?.jobs.removeAll { $0 == id }
            waiting.removeAll { $0 == id }
            return true
        }
        guard run.isSubmitted, run.jobs.isEmpty else { return false }
        self.run = nil
        finish(run)
        update()
        return true
    }

    private func finish(_ run: Run) {
        let step = run.step
        let failed = run.items.filter { $0.state == .failed }
        if let error = failed.first?.lastError ?? run.error, error != .cancelled {
            onPrompt?(.undoFailed(run.direction, names: failed.compactMap { $0.source?.path.name }, error))
        }
        if run.isLost {
            manager.removeAllActions(withTarget: step)
            return
        }
        switch run.direction {
        case .undo:
            let laterCount = step.laterCount
            takeBack(run.items, step)
            // Their folder is there now.
            if laterCount > 0, step.changes.count == laterCount { perform(.undo) }
        case .redo:
            let done = run.items.filter { $0.state == .done }
            guard let job = done.first?.jobID else { return }
            step.redone(by: job, run.items)
            known[job] = Known(step: step, items: Set(done.map(\.id)))
            // Done, but it may be that it cannot be undone.
            move(step, to: step.changes.isEmpty ? nil : .undo)
        }
    }

    /// With what is left, the step stays where it is.
    private func takeBack(_ items: [JobItem], _ step: UndoStep) {
        step.takeBack(items)
        if step.changes.isEmpty { move(step, to: step.canBeRedone ? .redo : nil) }
    }

    // MARK: - Steps

    /// The manager can only move the one that is next. Any other goes, as the order would be wrong.
    private func move(_ step: UndoStep, to side: UndoDirection?) {
        guard let side, isOn(step.side, step) else { return manager.removeAllActions(withTarget: step) }
        if side == .redo { manager.undo() } else { manager.redo() }
        step.side = side
        step.obstacle = nil
    }

    /// While the manager undoes, this registers the redo, and the other way round. The closure keeps the step alive.
    private func register(_ step: UndoStep) {
        manager.registerUndo(withTarget: step) { [weak self] step in self?.register(step) }
        manager.setActionUserInfoValue(step, forKey: Self.stepKey)
    }

    /// The one that is next.
    private func step(_ direction: UndoDirection) -> UndoStep? {
        switch direction {
        case .undo: manager.canUndo ? manager.undoActionUserInfoValue(forKey: Self.stepKey) as? UndoStep : nil
        case .redo: manager.canRedo ? manager.redoActionUserInfoValue(forKey: Self.stepKey) as? UndoStep : nil
        }
    }

    private func isOn(_ direction: UndoDirection, _ step: UndoStep) -> Bool { self.step(direction) === step }

    private func update() {
        show()
        checkObstacles()
    }

    private func show() {
        let (newUndo, newRedo) = (step(.undo)?.offer, step(.redo)?.offer)
        if newUndo != undo { undo = newUndo }
        if newRedo != redo { redo = newRedo }
    }

    /// Looks again whether the next steps are possible. Another app can have changed that, so also when the user comes
    /// back. `perform` looks once more.
    func checkObstacles() {
        check?.cancel()
        check = Task {
            for direction in [UndoDirection.undo, .redo] {
                // Several calls in a row are one check.
                guard !Task.isCancelled else { return }
                guard let step = step(direction) else { continue }
                let obstacle = await findObstacle(step.needs(direction))
                guard !Task.isCancelled else { return }
                if isOn(direction, step) { step.obstacle = obstacle }
            }
            show()
        }
    }
}
