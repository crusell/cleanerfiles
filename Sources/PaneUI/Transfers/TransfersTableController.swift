import AppCore
import AppKit
import EngineProtocol
import VFS

/// The full queue, one row per job with its items beneath when it is expanded (ui.md section 9.1). It follows the model:
/// what changes is written into the cells that exist, and no row is ever loaded again.
public final class TransfersTableController: NSViewController {
    enum RowKey: Hashable {
        case job(JobID)
        case item(JobID, JobItemID)

        var jobID: JobID {
            switch self {
            case .job(let id), .item(let id, _): id
            }
        }
    }

    private enum Column: String, CaseIterable {
        case direction, name, route, progress, speed, timeLeft, action

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
    }

    /// Only for a drag inside this table.
    static let dragType = NSPasteboard.PasteboardType("org.crusell.cleanerfiles.transfer-row")

    private let transfers: TransferQueueModel
    let table: TransferTable
    private let texts = TransferRowText()

    public var filter = TransferFilter.all {
        didSet {
            if filter != oldValue, isViewLoaded { rebuild() }
        }
    }
    /// The user wants to end these jobs, which are active. Whoever shows the table asks first.
    public var onCancelRequest: (([JobID]) -> Void)?
    /// The user wants to answer the open question of this job.
    public var onResolve: ((JobID) -> Void)?
    /// The folder that the job writes to, or that its targets were in; for an item, the folder that it went to.
    public var onReveal: ((Location) -> Void)?
    /// The table got or lost the focus.
    public var onFocusChange: ((Bool) -> Void)?

    private(set) var rows: [RowKey] = []
    private var shownJobs: [JobID] = []
    private var expanded: Set<JobID> = []
    /// The items of the expanded rows. A copy, because another window can collapse the same job.
    private var items: [JobID: (list: [JobItem], indexes: [JobItemID: Int])] = [:]

    /// Jobs with new values that their cells do not have yet.
    private var outdated: Set<JobID> = []

    /// Finished jobs whose bar has gone.
    private var faded: Set<JobID> = []
    private var fades: [JobID: Task<Void, Never>] = [:]
    var fadeDelay: TimeInterval = 3
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    public convenience init(transfers: TransferQueueModel) {
        self.init(transfers: transfers, table: TransferTable())
    }

    init(transfers: TransferQueueModel, table: TransferTable) {
        self.transfers = transfers
        self.table = table
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        for column in Column.allCases {
            table.addTableColumn(makeColumn(column))
        }
        table.rowHeight = 30
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.registerForDraggedTypes([Self.dragType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.setAccessibilityLabel(texts.text("transfer.table.label", "Transfers"))
        table.onKey = { [weak self] in self?.keyDown(with: $0, in: $1) ?? false }
        table.onFocus = { [weak self] in self?.onFocusChange?($0) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        view = scroll
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        transfers.observe(self) { [weak self] in self?.apply($0) }
        rebuild()
    }

    public override func viewWillLayout() {
        super.viewWillLayout()
        guard !outdated.isEmpty else { return }
        updateRows(of: outdated)
        outdated = []
    }

    public func focusTable() {
        view.window?.makeFirstResponder(table)
    }

    private func makeColumn(_ column: Column) -> NSTableColumn {
        let made = NSTableColumn(identifier: column.identifier)
        let (title, width, isFlexible): (String, CGFloat, Bool) =
            switch column {
            case .direction: ("", 18, false)
            case .name: (texts.text("transfer.column.name", "Name"), 200, true)
            case .route: (texts.text("transfer.column.route", "From → To"), 260, true)
            case .progress: (texts.text("transfer.column.progress", "Progress"), 150, false)
            case .speed: (texts.text("transfer.column.speed", "Speed"), 80, false)
            case .timeLeft: (texts.text("transfer.column.timeLeft", "Time Left"), 70, false)
            case .action: ("", 80, false)
            }
        made.title = title
        made.width = width
        made.minWidth = isFlexible ? 80 : width
        made.resizingMask = isFlexible ? [.autoresizingMask, .userResizingMask] : .userResizingMask
        if column == .direction {
            made.headerCell.setAccessibilityLabel(texts.text("transfer.column.direction", "Operation"))
        } else if column == .action {
            made.headerCell.setAccessibilityLabel(texts.text("transfer.column.action", "Action"))
        }
        return made
    }

    // MARK: - Following the model

    private func apply(_ change: TransferChange) {
        switch change {
        case .structure: rebuild()
        case .jobs(let ids):
            // A job can have entered or left what the filter shows. The same array costs nothing to compare.
            if filter != .all, transfers.jobs(filter) != shownJobs { rebuild() }
            // The events of one tick come one by one. The cells follow once, before the next frame.
            outdated.formUnion(ids)
            view.needsLayout = true
        case .items(let id):
            guard expanded.contains(id), let loaded = transfers.items(of: id) else { return }
            take(loaded.items, of: id)
            rebuild()
            updateRows(of: [id])
        case .problem: break
        }
    }

    private func take(_ loaded: [JobItem], of job: JobID) {
        items[job] = (loaded, Dictionary(uniqueKeysWithValues: loaded.enumerated().map { ($1.id, $0) }))
    }

    private func item(_ item: JobItemID, of job: JobID) -> JobItem? {
        guard let items = items[job], let index = items.indexes[item] else { return nil }
        return items.list[index]
    }

    /// Makes the rows anew and tells the table what was removed and inserted. The selection and the expanded rows stay.
    private func rebuild() {
        for id in expanded where transfers.job(id) == nil {
            expanded.remove(id)
            items[id] = nil
        }
        for (id, fade) in fades where transfers.job(id) == nil {
            fade.cancel()
            fades[id] = nil
        }
        shownJobs = transfers.jobs(filter)
        var new: [RowKey] = []
        new.reserveCapacity(shownJobs.count)
        for id in shownJobs {
            new.append(.job(id))
            if expanded.contains(id) { new += (items[id]?.list ?? []).map { .item(id, $0.id) } }
        }
        guard new != rows else { return }

        let selected = Set(table.selectedRowIndexes.map { rows[$0] })
        let (removed, inserted) = Self.difference(from: rows, to: new)
        rows = new
        table.beginUpdates()
        table.removeRows(at: removed, withAnimation: [])
        table.insertRows(at: inserted, withAnimation: [])
        table.endUpdates()
        if !selected.isEmpty {
            let indexes = IndexSet(new.indices.filter { selected.contains(new[$0]) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
    }

    /// The rows to remove, as indexes of `old`, and then to insert, as indexes of `new`. The keys are unique. A row that
    /// has moved is in both; as few as possible are: those outside a longest run that has kept its order.
    static func difference(from old: [RowKey], to new: [RowKey]) -> (removed: IndexSet, inserted: IndexSet) {
        let oldIndexes = Dictionary(uniqueKeysWithValues: old.enumerated().map { ($1, $0) })
        // `ends[n]` is the position in `new` of the smallest last element of an increasing run of length n + 1.
        var ends: [Int] = []
        var before = [Int](repeating: -1, count: new.count)
        let from = new.map { oldIndexes[$0] }
        for (position, index) in from.enumerated() {
            guard let index else { continue }
            var (low, high) = (0, ends.count)
            while low < high {
                let middle = (low + high) / 2
                if from[ends[middle]]! < index { low = middle + 1 } else { high = middle }
            }
            if low > 0 { before[position] = ends[low - 1] }
            if low == ends.count { ends.append(position) } else { ends[low] = position }
        }
        var removed = IndexSet(old.indices)
        var inserted = IndexSet(new.indices)
        var position = ends.last ?? -1
        while position >= 0 {
            removed.remove(from[position]!)
            inserted.remove(position)
            position = before[position]
        }
        return (removed, inserted)
    }

    /// Writes new values into the cells of these jobs that exist, also those just outside what is visible.
    private func updateRows(of ids: Set<JobID>) {
        table.enumerateAvailableRowViews { _, row in
            guard row < rows.count, ids.contains(rows[row].jobID), let content = content(of: rows[row]) else { return }
            for (index, column) in table.tableColumns.enumerated() {
                guard let kind = Column(rawValue: column.identifier.rawValue),
                    let cell = table.view(atColumn: index, row: row, makeIfNecessary: false)
                else { continue }
                configure(cell, kind, rows[row], content)
            }
        }
    }

    // MARK: - Content

    private func content(of key: RowKey) -> TransferRowContent? {
        guard let job = transfers.job(key.jobID) else { return nil }
        switch key {
        case .job: return texts.content(of: job, waitingForEngine: transfers.isWaitingForEngine)
        case .item(let id, let item):
            guard let item = self.item(item, of: id) else { return nil }
            return texts.content(of: item, job: job, waitingForEngine: transfers.isWaitingForEngine)
        }
    }

    private func configure(_ cell: NSView, _ column: Column, _ key: RowKey, _ content: TransferRowContent) {
        switch (column, cell) {
        case (.direction, let cell as TransferIconCell):
            cell.show(symbol: content.symbol, label: content.symbolLabel)
        case (.name, let cell as TransferNameCell):
            let isJob = key == .job(key.jobID)
            cell.show(
                .init(text: content.name, isName: true, isBold: content.isGroup),
                expanded: isJob ? expanded.contains(key.jobID) : nil,
                disclosureLabel: texts.text("transfer.disclosure", "Show the items of \(content.name)"))
            cell.onToggle = { [weak self] in self?.toggle(key.jobID) }
        case (.route, let cell as TransferTextCell):
            cell.show(.init(text: content.detail, tone: content.tone))
            if cell.toolTip != content.toolTip { cell.toolTip = content.toolTip }
        case (.progress, let cell as TransferProgressCell):
            let isFaded = hasFaded(key.jobID, content)
            cell.name = content.name
            cell.show(
                isFaded ? .hidden : content.bar, percent: isFaded ? "" : content.percent,
                animates: !reducesMotion())
        case (.speed, let cell as TransferTextCell):
            cell.show(.init(text: content.speed, isTrailing: true))
        case (.timeLeft, let cell as TransferTextCell):
            cell.show(.init(text: content.timeLeft, isTrailing: true))
        case (.action, let cell as TransferActionCell):
            cell.show(content.action, title: buttonTitle(content.action), label: content.actionLabel)
            cell.onPress = { [weak self, weak cell] in
                if let action = cell?.action { self?.perform(action, on: key.jobID) }
            }
        default: break
        }
    }

    /// Of an action that is a button with text.
    private func buttonTitle(_ action: TransferRowContent.Action?) -> String {
        action == .resolve
            ? texts.text("transfer.button.resolve", "Resolve…") : texts.text("transfer.button.retry", "Retry")
    }

    /// True once the bar of a finished job has had its time. Starts the wait for it.
    private func hasFaded(_ id: JobID, _ content: TransferRowContent) -> Bool {
        guard content.bar == .green else {
            faded.remove(id)
            return false
        }
        if faded.contains(id) { return true }
        let left = content.finishedAt.map { $0.timeIntervalSinceNow + fadeDelay } ?? 0
        if left <= 0 { return true }
        if fades[id] == nil {
            fades[id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(left))
                if !Task.isCancelled { self?.fade(id) }
            }
        }
        return false
    }

    private func fade(_ id: JobID) {
        fades[id] = nil
        faded.insert(id)
        guard let row = rows.firstIndex(of: .job(id)),
            let column = table.tableColumns.firstIndex(where: { $0.identifier == Column.progress.identifier }),
            let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? TransferProgressCell
        else { return }
        cell.show(.hidden, percent: "", animates: false, fades: !reducesMotion())
    }

    // MARK: - Expanding and paging

    func toggle(_ id: JobID) {
        if expanded.remove(id) != nil {
            items[id] = nil
            transfers.forgetItems(of: id)
        } else {
            expanded.insert(id)
            // Another window may have read them already.
            if let loaded = transfers.items(of: id) {
                take(loaded.items, of: id)
            } else {
                Task { await transfers.loadItems(of: id) }
            }
        }
        rebuild()
        updateRows(of: [id])
    }

    /// The row of the last item that has been read has a view, so its end has come into view.
    private func loadMore(after key: RowKey) {
        guard case .item(let id, let item) = key, items[id]?.list.last?.id == item,
            transfers.items(of: id)?.hasMore != false
        else { return }
        Task {
            if transfers.items(of: id) == nil {
                await transfers.loadItems(of: id)
            } else {
                await transfers.loadMoreItems(of: id)
            }
        }
    }

    // MARK: - Actions

    private func perform(_ action: TransferRowContent.Action, on id: JobID) {
        switch action {
        case .cancel: onCancelRequest?([id])
        case .pause: Task { await transfers.pause([id]) }
        case .resume: Task { await transfers.resume([id]) }
        case .retry:
            Task {
                await transfers.retryFailed(id)
                // The model reads them again only while it has them.
                if expanded.contains(id), transfers.items(of: id) == nil { await transfers.loadItems(of: id) }
            }
        case .resolve: onResolve?(id)
        case .reveal: reveal(.job(id))
        }
    }

    private func reveal(_ key: RowKey) {
        guard let job = transfers.job(key.jobID) else { return }
        var folder = texts.destination(of: job.job.spec.operation)
        if case .item(let id, let item) = key, let destination = self.item(item, of: id)?.destination {
            folder = destination.folder
        }
        if let folder { onReveal?(folder) }
    }

    // MARK: - Keys

    /// Space, ⌫, ↩, ← and → (ui.md section 3.1).
    private func keyDown(with event: NSEvent, in table: NSTableView) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        let selected = table.selectedRowIndexes.compactMap { $0 < rows.count ? rows[$0] : nil }
        let jobs = selected.compactMap { key in
            if case .job(let id) = key { transfers.job(id) } else { nil }
        }
        switch event.charactersIgnoringModifiers?.unicodeScalars.first?.value {
        case 0x20:
            let pausable = jobs.filter(\.canPause).map(\.id)
            let paused = jobs.filter { $0.job.state == .paused }.map(\.id)
            if !pausable.isEmpty {
                Task { await transfers.pause(pausable) }
            } else if !paused.isEmpty {
                Task { await transfers.resume(paused) }
            }
        case 0x7F, 0x08, UInt32(NSDeleteFunctionKey):
            let active = jobs.filter { !$0.job.state.isTerminal }.map(\.id)
            let finished = jobs.filter { $0.job.state.isTerminal }.map(\.id)
            if !finished.isEmpty { Task { await transfers.remove(finished) } }
            if !active.isEmpty { onCancelRequest?(active) }
        case 0x0D, 0x03:
            if let first = selected.first { reveal(first) }
        case UInt32(NSRightArrowFunctionKey):
            for job in jobs where !expanded.contains(job.id) { toggle(job.id) }
        case UInt32(NSLeftArrowFunctionKey):
            if jobs.isEmpty, let id = selected.first?.jobID, let row = rows.firstIndex(of: .job(id)) {
                // From an item to its job.
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
            for job in jobs where expanded.contains(job.id) { toggle(job.id) }
        default: return false
        }
        return true
    }

    // MARK: - Reordering

    private func isWaiting(_ row: Int) -> JobID? {
        guard rows.indices.contains(row), case .job(let id) = rows[row], transfers.job(id)?.job.state == .queued else {
            return nil
        }
        return id
    }

    /// Where a waiting job goes when it is dropped above `row`: before that job, or last for `.some(nil)`. nil where it
    /// cannot go: only a place next to a waiting row will do.
    func dropTarget(of dragged: JobID, above row: Int) -> JobID?? {
        guard row >= 0, row <= rows.count else { return nil }
        // Not between a job and its items.
        if row < rows.count, case .item = rows[row] { return nil }
        let order = transfers.order
        let target: JobID?
        if let waiting = isWaiting(row) {
            target = waiting
        } else if row > 0, let above = isWaiting(rows.prefix(row).lastIndex { $0 == .job($0.jobID) } ?? 0),
            let index = order.firstIndex(of: above)
        {
            target = index + 1 < order.count ? order[index + 1] : nil
        } else {
            return nil
        }
        // Where it already is.
        guard target != dragged, let index = order.firstIndex(of: dragged),
            target != (index + 1 < order.count ? order[index + 1] : nil)
        else { return nil }
        return .some(target)
    }

    @discardableResult func drop(_ dragged: JobID, above row: Int) -> Bool {
        guard let target = dropTarget(of: dragged, above: row) else { return false }
        Task { await transfers.reorder(dragged, before: target) }
        return true
    }

    private func dragged(_ info: any NSDraggingInfo) -> JobID? {
        guard (info.draggingSource as AnyObject?) === table else { return nil }
        return info.draggingPasteboard.string(forType: Self.dragType).flatMap(JobID.init(uuidString:))
    }
}

extension TransfersTableController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), row < rows.count,
            let content = content(of: rows[row])
        else { return nil }
        let cell =
            tableView.makeView(withIdentifier: column.identifier, owner: nil)
            ?? {
                let cell: NSView =
                    switch column {
                    case .direction: TransferIconCell()
                    case .name: TransferNameCell()
                    case .route, .speed, .timeLeft: TransferTextCell()
                    case .progress: TransferProgressCell()
                    case .action: TransferActionCell()
                    }
                cell.identifier = column.identifier
                return cell
            }()
        configure(cell, column, rows[row], content)
        if column == .name { loadMore(after: rows[row]) }
        return cell
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = TransferRowView()
        rowView.label = { [weak self] in
            guard let self, case let row = table.row(for: $0), rows.indices.contains(row) else { return nil }
            return content(of: rows[row]).map(texts.rowLabel)
        }
        return rowView
    }

    public func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard let id = isWaiting(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: Self.dragType)
        return item
    }

    public func tableView(
        _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard dropOperation == .above, let id = dragged(info), dropTarget(of: id, above: row) != nil else { return [] }
        return .move
    }

    public func tableView(
        _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        guard let id = dragged(info) else { return false }
        return drop(id, above: row)
    }
}

/// The table of the transfers, which tells its controller of keys and of the focus.
class TransferTable: NSTableView {
    var onKey: ((NSEvent, NSTableView) -> Bool)?
    var onFocus: ((Bool) -> Void)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event, self) != true { super.keyDown(with: event) }
    }

    override func becomeFirstResponder() -> Bool {
        let did = super.becomeFirstResponder()
        if did { onFocus?(true) }
        return did
    }

    override func resignFirstResponder() -> Bool {
        let did = super.resignFirstResponder()
        if did { onFocus?(false) }
        return did
    }
}
