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
    /// The steps of the jobs, as long as the manager has them. A job can end again after Retry.
    @ObservationIgnored private var steps: [JobID: WeakStep] = [:]
    private struct WeakStep {
        weak var step: UndoStep?
    }

    /// An undo or redo whose jobs have not all ended.
    private struct Run {
        let step: UndoStep
        let direction: UndoDirection
        /// nil until all are submitted.
        var jobs: [JobID]?
        /// Why one of them was not accepted.
        var error: VFSError?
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
                var jobs: [JobID] = []
                for spec in step.specs(direction) {
                    do {
                        jobs.append(try await transfers.submit(spec, from: window))
                    } catch {
                        run?.error = TransferQueueModel.vfsError(error)
                        break
                    }
                }
                // A job that has left the queue by now gets no row.
                await transfers.listed()
                run?.jobs = jobs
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
        guard worker == nil, run?.jobs != nil || !waiting.isEmpty else { return }
        worker = Task {
            while await dealWithNext() {}
            worker = nil
        }
    }

    /// While an undo or redo runs, other jobs wait: what they did comes after it. Returns whether there was something.
    private func dealWithNext() async -> Bool {
        guard let transfers else { return false }
        if let run {
            // A row that has gone was removed.
            guard let jobs = run.jobs, jobs.allSatisfy({ transfers.job($0)?.job.state.isTerminal != false }) else {
                return false
            }
            await finish(run, jobs, transfers)
            waiting.removeAll(where: jobs.contains)
            self.run = nil
            update()
            return true
        }
        guard let id = waiting.first else { return false }
        // Whose job it is may still become known, and the observers are told.
        if transfers.origin(of: id) == nil, transfers.isSubmitting { return false }
        waiting.removeFirst()
        guard transfers.origin(of: id) == window, let job = transfers.job(id)?.job, job.spec.origin != .undo,
            let kind = UndoStep.kind(of: job.spec.operation), let items = try? await transfers.allItems(of: id)
        else { return true }
        if let known = steps[id] {
            // Retry has done more of it. After an undo the step is no longer about this job.
            if let step = known.step, step.job == id, isOn(.undo, step) {
                step.record(items)
                update()
            }
        } else if let step = UndoStep(job, kind, items) {
            steps = steps.filter { $0.value.step != nil }
            steps[id] = WeakStep(step: step)
            // This also clears what could be redone.
            manager.beginUndoGrouping()
            register(step)
            manager.endUndoGrouping()
            update()
        }
        return true
    }

    /// The step changes sides if anything was done.
    private func finish(_ run: Run, _ jobs: [JobID], _ transfers: TransferQueueModel) async {
        let step = run.step
        var items: [JobItem] = []
        var error = run.error
        for id in jobs {
            guard let job = transfers.job(id)?.job, let new = try? await transfers.allItems(of: id) else {
                // Nobody knows what it has done.
                manager.removeAllActions(withTarget: step)
                return
            }
            items += new
            error = error ?? job.summary?.frequentErrors.first?.error
        }
        let failed = items.filter { $0.state == .failed }
        if let error = failed.first?.lastError ?? error, error != .cancelled {
            let names = failed.compactMap { $0.source?.path.name }
            onPrompt?(.undoFailed(run.direction, names: names, error))
        }
        guard items.contains(where: { $0.state == .done }), isOn(run.direction, step) else { return }
        if run.direction == .undo {
            manager.undo()
        } else {
            step.job = jobs[0]
            steps[jobs[0]] = WeakStep(step: step)
            step.record(items)
            manager.redo()
            // Done, but it cannot be undone.
            if step.changes.isEmpty { manager.removeAllActions(withTarget: step) }
        }
        step.obstacle = nil
    }

    // MARK: - Steps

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
