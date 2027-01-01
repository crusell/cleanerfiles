import EngineProtocol
import Foundation
import Observation
import VFS

/// Rename Items… (ui.md section 9.4, design-spec.md section 14): the rules, the preview and the one `renameBatch` job.
/// The items and their order are fixed when the sheet opens. The folder's other names follow the listing, so that the
/// problems stay those of what is in the folder now.
@MainActor @Observable
public final class BatchRenameModel: Identifiable {
    /// What the sheet is doing.
    public enum Phase: Equatable, Sendable {
        case editing
        /// New names are being made and the job submitted.
        case submitting
        case renaming(JobID)
        /// The job has ended with items that did not get their new names, or was stopped.
        case ended(JobID)
    }

    /// What became of an item in the job.
    public enum Outcome: Equatable, Sendable {
        case renamed
        case failed(VFSError?)
        case cancelled
        case waiting

        public var isFailed: Bool { if case .failed = self { true } else { false } }
    }

    /// What the footer says, most important first.
    public enum Status: Equatable, Sendable {
        case submitFailed(VFSError)
        case failed(Int)
        /// The index of the first rule that cannot be used.
        case ruleProblem(Int)
        case duplicates(Int)
        case taken(Int)
        case invalid(Int)
        case nothingChanges
        case ready
        /// Nothing to say: the preview is being computed, or the job runs.
        case working
    }

    public let id = UUID()
    public let folder: Location
    /// Of the items, in the pane's sort order.
    public let names: [FileName]
    public var rules: [RenameRule] = [.replaceText(RenameRule.ReplaceText())] {
        didSet {
            guard rules != oldValue else { return }
            submitError = nil
            recompute()
        }
    }
    public private(set) var preview = BatchRenamePreview.empty {
        didSet { if preview.ruleProblems != ruleProblems { ruleProblems = preview.ruleProblems } }
    }
    /// Those of `preview`, kept apart so that the rules are not drawn again for each new preview.
    public private(set) var ruleProblems: [Int: RenameRule.Problem] = [:]
    public private(set) var phase = Phase.editing
    /// By the old name. Empty until the job has ended without renaming everything.
    public private(set) var outcomes: [FileName: Outcome] = [:] {
        didSet { failedCount = outcomes.values.count(where: \.isFailed) }
    }
    public private(set) var failedCount = 0
    /// The engine retries the failed items of a job that has ended by itself, not of one that was stopped.
    public private(set) var canRetry = false
    /// Why the job could not be submitted. Gone when a rule changes.
    public private(set) var submitError: VFSError?
    /// The undo step of a rename covers the local file system only (transfers.md section 20.4).
    public let isUndoable: Bool

    /// Closes the sheet.
    @ObservationIgnored var onClose: (() -> Void)?
    @ObservationIgnored package var timeZone = TimeZone.current
    @ObservationIgnored private let items: [(FileName, RenameItem)]
    @ObservationIgnored private var folderNames: [FileName]
    @ObservationIgnored private let caseSensitive: Bool
    @ObservationIgnored private let transfers: TransferQueueModel?
    @ObservationIgnored private let window: WindowID?
    @ObservationIgnored private let fileSystem: (any FileSystem)?
    @ObservationIgnored private var computation: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var submitting: Task<Void, Never>?
    /// Whether the job has had a row in the queue.
    @ObservationIgnored private var hasRow = false
    /// The rows that the table shows first, computed before the others.
    private static let visibleRows = 0..<40
    /// Raised by each change, so that a late result is dropped.
    @ObservationIgnored private var generation = 0

    /// `entries`: the selected ones, in the pane's sort order. `folder`: every entry of the folder, hidden ones too.
    init(
        folder: Location, entries: [Entry], folderEntries: [Entry], caseSensitive: Bool,
        transfers: TransferQueueModel?, window: WindowID?, fileSystem: (any FileSystem)?
    ) {
        self.folder = folder
        names = entries.map(\.name)
        items = entries.map { ($0.name, RenameItem($0)) }
        folderNames = folderEntries.map(\.name)
        self.caseSensitive = caseSensitive
        self.transfers = transfers
        self.window = window
        self.fileSystem = fileSystem
        isUndoable = folder.fileSystem == .local
        transfers?.observe(self) { [weak self] change in self?.queueChanged(change) }
        recompute()
    }

    /// Follows the listing of the folder until the sheet closes. `isSameFolder` says whether the rows are still those
    /// of this folder.
    func follow(_ changes: AsyncStream<ListingUpdate>, while isSameFolder: @escaping @MainActor () -> Bool) {
        following = Task { [weak self] in
            for await update in changes {
                guard let self, isSameFolder() else { return }
                self.folderChanged(update.rows.entries.map(\.name))
            }
        }
    }

    package func folderChanged(_ names: [FileName]) {
        guard names != folderNames else { return }
        folderNames = names
        guard phase == .editing, preview.isComplete else { return recompute() }
        // The new names stay: only the problems are looked for again.
        computation?.cancel()
        generation += 1
        let (generation, preview, caseSensitive) = (generation, preview, caseSensitive)
        computation = Task { [weak self] in
            let found = await Self.problems(of: preview, in: names, caseSensitive: caseSensitive)
            guard let self, self.generation == generation else { return }
            self.preview = found
        }
    }

    // MARK: - Rules

    public func addRule(_ rule: RenameRule, after index: Int) {
        rules.insert(rule, at: min(index + 1, rules.count))
    }

    /// The last rule stays, as an empty Replace Text rule.
    public func removeRule(at index: Int) {
        guard rules.indices.contains(index) else { return }
        if rules.count == 1 {
            rules = [.replaceText(RenameRule.ReplaceText())]
        } else {
            rules.remove(at: index)
        }
    }

    public func moveRule(from source: Int, to destination: Int) {
        guard rules.indices.contains(source) else { return }
        let rule = rules.remove(at: source)
        rules.insert(rule, at: min(max(destination, 0), rules.count))
    }

    // MARK: - Preview

    /// Whether Rename can be chosen.
    public var canApply: Bool { phase == .editing && preview.canApply }

    /// The new names of the visible rows first, then all of them with their problems, both off the main actor.
    private func recompute() {
        guard phase == .editing else { return }
        computation?.cancel()
        generation += 1
        let generation = generation
        let (items, rules, folder, caseSensitive, timeZone) = (items, rules, folderNames, caseSensitive, timeZone)
        let visible = Self.visibleRows.clamped(to: 0..<items.count)
        let earlier = preview.rows
        computation = Task { [weak self] in
            if !visible.isEmpty, visible.count < items.count {
                let rows = await Self.rows(items[visible], rules: rules, timeZone: timeZone)
                guard let self, self.generation == generation else { return }
                self.preview = Self.partial(rows, at: visible, items: items, earlier: earlier, rules: rules)
            }
            guard
                let preview = await Self.preview(
                    items: items, rules: rules, folder: folder, caseSensitive: caseSensitive, timeZone: timeZone),
                let self, self.generation == generation
            else { return }
            self.preview = preview
        }
    }

    /// Waits until the preview is complete. For tests.
    package func computed() async {
        await computation?.value
    }

    @concurrent private static func rows(
        _ items: ArraySlice<(FileName, RenameItem)>, rules: [RenameRule], timeZone: TimeZone
    ) async -> [BatchRenameRow] {
        BatchRenamePreview.rows(items, rules: CompiledRules(rules, timeZone: timeZone))
    }

    @concurrent private static func preview(
        items: [(FileName, RenameItem)], rules: [RenameRule], folder: [FileName], caseSensitive: Bool,
        timeZone: TimeZone
    ) async -> BatchRenamePreview? {
        BatchRenamePreview.compute(
            items: items, rules: rules, folder: folder, caseSensitive: caseSensitive, timeZone: timeZone)
    }

    @concurrent private static func problems(
        of preview: BatchRenamePreview, in folder: [FileName], caseSensitive: Bool
    ) async -> BatchRenamePreview {
        var preview = preview
        preview.findProblems(in: folder, caseSensitive: caseSensitive)
        return preview
    }

    /// The visible rows, and the others as they were, or unchanged.
    private static func partial(
        _ rows: [BatchRenameRow], at visible: Range<Int>, items: [(FileName, RenameItem)],
        earlier: [BatchRenameRow], rules: [RenameRule]
    ) -> BatchRenamePreview {
        var all =
            earlier.count == items.count
            ? earlier
            : items.enumerated().map { BatchRenameRow(id: $0, oldName: $1.0, newName: $1.1.name, unmatchedRule: nil) }
        all.replaceSubrange(visible, with: rows)
        return BatchRenamePreview(rows: all, ruleProblems: [:], isComplete: false)
    }

    // MARK: - Job

    /// Submits one `renameBatch` job with every pair whose name changes.
    public func apply() {
        guard canApply, let transfers, let fileSystem else { return }
        let changed = preview.rows.filter { !$0.isUnchanged }.map { ($0.oldName, $0.newName) }
        phase = .submitting
        submitError = nil
        let (folder, window) = (folder, window)
        submitting = Task {
            do {
                let renames = try await Self.pairs(changed, on: fileSystem)
                let spec = JobSpec(operation: .renameBatch(directory: folder, renames: renames))
                let job = try await transfers.submit(spec, from: window)
                phase = .renaming(job)
                // A job that has left the queue by now gets no row, and without one nobody knows how it ended.
                await transfers.listed()
                if transfers.job(job) == nil { return close() }
                queueChanged(.jobs([job]))
            } catch {
                phase = .editing
                submitError = TransferQueueModel.vfsError(error)
                recompute()
            }
        }
    }

    /// The new names as the file system writes them.
    @concurrent package static func pairs(
        _ changed: [(FileName, String)], on fileSystem: any FileSystem
    ) async throws -> [RenamePair] {
        var pairs: [RenamePair] = []
        pairs.reserveCapacity(changed.count)
        for (old, new) in changed {
            try Task.checkCancellation()
            pairs.append(RenamePair(from: old, to: try await fileSystem.makeName(new)))
        }
        return pairs
    }

    /// Stop: the items already renamed stay renamed.
    public func stop() {
        guard case .renaming(let job) = phase, let transfers else { return }
        Task { await transfers.cancel([job]) }
    }

    /// Retry N Failed: the same job again, never a second one. The phase changes when the job runs again, which a request
    /// that the engine refuses never brings about.
    public func retryFailed() {
        guard case .ended(let job) = phase, canRetry, let transfers else { return }
        Task { await transfers.retryFailed(job) }
    }

    /// What the footer says.
    public var status: Status {
        if let submitError { return .submitFailed(submitError) }
        if case .ended = phase, failedCount > 0 { return .failed(failedCount) }
        guard phase == .editing else { return .working }
        if let rule = ruleProblems.keys.min() { return .ruleProblem(rule) }
        guard preview.isComplete else { return .working }
        if preview.duplicateCount > 0 { return .duplicates(preview.duplicateCount) }
        if preview.takenCount > 0 { return .taken(preview.takenCount) }
        if preview.problemCount > 0 { return .invalid(preview.problemCount) }
        return preview.changedCount == 0 ? .nothingChanges : .ready
    }

    /// Items done, and all items, while the job runs.
    public var progress: (done: Int, total: Int)? {
        guard case .renaming(let job) = phase, let counters = transfers?.job(job)?.job.counters else { return nil }
        return (counters.itemsDone + counters.itemsFailed + counters.itemsSkipped, counters.itemsTotal)
    }

    /// While the job is being submitted this is Cancel too: making the new names can wait for a server.
    public func close() {
        submitting?.cancel()
        computation?.cancel()
        following?.cancel()
        reading?.cancel()
        onClose?()
    }

    private var job: JobID? {
        switch phase {
        case .renaming(let job), .ended(let job): job
        case .editing, .submitting: nil
        }
    }

    private func queueChanged(_ change: TransferChange) {
        guard let job, let transfers else { return }
        switch change {
        case .jobs(let ids) where ids.contains(job): break
        case .structure: break
        default: return
        }
        guard let row = transfers.job(job) else {
            // Left the queue after it had a row: nothing more will be told of it.
            if hasRow { close() }
            return
        }
        hasRow = true
        guard row.job.state.isTerminal else {
            // Retried, here or in the transfers panel.
            if phase == .ended(job) {
                reading?.cancel()
                phase = .renaming(job)
                outcomes = outcomes.mapValues { $0 == .renamed ? .renamed : .waiting }
            }
            return
        }
        if row.job.state == .completed, row.job.counters.itemsFailed == 0 {
            return close()
        }
        phase = .ended(job)
        canRetry = row.job.state != .cancelled
        // A cancel can give files of a swap their old names back just after the end, so the items are read on
        // every later change too.
        reading?.cancel()
        reading = Task { await readOutcomes(of: job) }
    }

    private func readOutcomes(of job: JobID) async {
        guard let transfers, let items = try? await transfers.allItems(of: job), !Task.isCancelled,
            phase == .ended(job)
        else { return }
        var outcomes: [FileName: Outcome] = [:]
        for item in items {
            guard let name = item.source?.path.components.last else { continue }
            outcomes[name] =
                switch item.state {
                case .done: .renamed
                case .failed: .failed(item.lastError)
                case .cancelled, .skipped: .cancelled
                default: .waiting
                }
        }
        self.outcomes = outcomes
    }
}

extension RenameItem {
    /// The dates are those that the pane's Date columns show.
    init(_ entry: Entry, timeZone: TimeZone = .current) {
        self.init(
            name: entry.name.display, isFolder: entry.isFolder, modified: entry.modified?.shownDate(in: timeZone),
            created: entry.created?.shownDate(in: timeZone))
    }
}
