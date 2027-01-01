import EngineProtocol
import Foundation
import Observation
import VFS

/// What the inspector of a window shows and changes: the selection of the active tab, or its folder (ui.md section 9.8).
/// It reads nothing while the inspector is hidden.
@MainActor @Observable
public final class InspectorModel {
    public enum Content: Equatable, Sendable {
        case item(InspectorItem)
        case several(InspectorSummary)

        fileprivate var isKnown: Bool {
            switch self {
            case .item(let item): item.entry != nil
            case .several: true
            }
        }
    }

    /// The shown value is the one asked for until the job has ended.
    private struct Edit {
        enum State {
            case running, done
            case failed(VFSError?)
        }

        let id = UUID()
        let changes: AttributeChanges
        var state = State.running
    }

    private struct Followed {
        let field: InspectorField
        let edit: UUID
        /// Without this a job whose row is still to come would count as removed.
        var hadRow = false
    }

    /// What is shown, and whether it is still the same.
    private struct Subject: Equatable {
        let tab: ObjectIdentifier
        let visit: Int
        let names: Set<FileName>
    }

    /// As many walks at a time for each connection (ui.md section 17, decision 12).
    private static let walks = 2

    public private(set) var content: Content?
    /// Only of a local item, and nil until it has been read.
    public private(set) var finder: FinderDetails?
    /// When the values were last read. They stay without a connection.
    public private(set) var readAt: Date?
    /// Why the values that are not in the listing are missing.
    public private(set) var detailsError: VFSError?
    private var edits: [InspectorField: Edit] = [:]
    /// Only of results, which can lie on another volume than the folder of their tab.
    private var itemCapabilities: Capabilities?
    private var sizes: [Location: FolderSize] = [:]

    @ObservationIgnored private weak var window: WindowModel?
    @ObservationIgnored private let services: FolderServices
    @ObservationIgnored private let connections: ConnectionStates?
    /// An arrow key that is held down passes items faster than this, and nothing is read for them.
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private var subject: Subject?
    @ObservationIgnored private var wasConnected = true
    /// The entry of the shown item as the listing has it.
    @ObservationIgnored private var listed: Entry?
    /// The sizes were asked for before it was known what is shown.
    @ObservationIgnored private var wantsSize = false
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var followingListings: [ObjectIdentifier: Task<Void, Never>] = [:]
    @ObservationIgnored private var followed: [JobID: Followed] = [:]
    @ObservationIgnored private var waiting: [Location] = []
    @ObservationIgnored private var measuring: [Location: Task<Void, Never>] = [:]

    init(
        window: WindowModel, services: FolderServices, connections: ConnectionStates?,
        pause: Duration = .milliseconds(100)
    ) {
        self.window = window
        self.services = services
        self.connections = connections
        self.pause = pause
        window.transfers?.observe(self) { [weak self] _ in self?.queueChanged() }
        follow()
    }

    isolated deinit {
        reading?.cancel()
        for task in followingListings.values { task.cancel() }
        for task in measuring.values { task.cancel() }
    }

    private var tab: TabModel? { window.map { $0.pane($0.activePane).currentTab } }

    // MARK: - Following the window

    private func follow() {
        track(for: self) {
            guard let window, let tab else { return }
            _ = (window.inspectorVisible, tab.visit, tab.selection.names, isConnected)
            for pane in [window.panes.first, window.panes.second] { _ = pane.currentTab.listing }
        } onChange: { model in
            Task { [weak model] in model?.follow() }
        }
        followListings()
        update()
    }

    /// Of both panes: a size goes when its folder is read again, whichever pane is active. Listings are not observable.
    private func followListings() {
        guard let window else { return }
        let tabs = [window.panes.first.currentTab, window.panes.second.currentTab]
        let shown = Set(tabs.map { ObjectIdentifier($0.listing) })
        for (id, task) in followingListings where !shown.contains(id) {
            task.cancel()
            followingListings[id] = nil
        }
        for tab in tabs where followingListings[ObjectIdentifier(tab.listing)] == nil {
            let changes = tab.listing.changes
            followingListings[ObjectIdentifier(tab.listing)] = Task { [weak self, weak tab] in
                for await update in changes {
                    guard !Task.isCancelled, let self, let tab else { return }
                    if update.isRefreshing { dropSizes(around: tab.location) }
                    if tab === self.tab { self.update(rowsChanged: true) }
                }
            }
        }
    }

    private func update(rowsChanged: Bool = false) {
        guard let window, let tab, window.inspectorVisible else {
            subject = nil
            content = nil
            reading?.cancel()
            cancelMeasuring()
            return
        }
        let new = Subject(tab: ObjectIdentifier(tab), visit: tab.visit, names: tab.selection.names)
        let isConnected = isConnected
        let isBack = isConnected && !wasConnected
        wasConnected = isConnected
        if !isConnected { cancelMeasuring() }
        if new != subject {
            if subject != nil { wantsSize = false }
            subject = new
            content = nil
            listed = nil
            finder = nil
            readAt = nil
            detailsError = nil
            itemCapabilities = nil
            edits = [:]
            cancelMeasuring()
        } else if !rowsChanged, !isBack, content != nil {
            return
        }
        if new.names.count > 1 { summarise(tab) } else { showItem(of: tab) }
    }

    private func showItem(of tab: TabModel) {
        let folder = tab.location
        if tab.selection.names.isEmpty {
            let item = InspectorItem(location: folder, entry: nil)
            // Its values stay until they have been read again.
            if content == nil { content = .item(item) } else if !isSettled(tab) { return }
            read(item)
        } else if let entry = tab.selectedEntry, let path = tab.path(of: entry) {
            let item = InspectorItem(location: Location(fileSystem: folder.fileSystem, path: path), entry: entry)
            if entry != listed {
                listed = entry
                content = .item(item)
                calculateIfWanted()
            } else if !isSettled(tab) {
                return
            }
            // Also for the same row: the listing does not have the tags.
            read(item)
        } else {
            // Not listed yet, hidden by the filter or gone.
            content = nil
            listed = nil
        }
    }

    /// Each batch of a long listing would start the reading anew, which then waits for the end.
    private func isSettled(_ tab: TabModel) -> Bool { tab.listing.state == .loaded && !tab.listing.isRefreshing }

    /// The values that the listing does not have, and those of the folder itself.
    private func read(_ item: InspectorItem, after pause: Duration? = nil) {
        reading?.cancel()
        let location = item.location
        guard isConnected(location.fileSystem), let fileSystem = services.fileSystem(location.fileSystem) else {
            return
        }
        let needsCapabilities = tab?.showsResults == true && itemCapabilities == nil
        let wait = pause ?? self.pause
        reading = Task { [weak self, services] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            do {
                let entry = try await fileSystem.stat(location.path, followSymlinks: false)
                let finder = location.fileSystem == .local ? try? await services.finderDetails(location.path) : nil
                let capabilities =
                    needsCapabilities ? try? await fileSystem.capabilities(at: location.path) : nil
                guard !Task.isCancelled, let self else { return }
                // The name of the listing stays: that of a result has the way to it in it.
                content = .item(InspectorItem(location: location, entry: entry.named(item.entry?.name)))
                self.finder = finder
                readAt = .now
                detailsError = nil
                if let capabilities { itemCapabilities = capabilities }
                dropEndedEdits()
                calculateIfWanted()
            } catch {
                guard !Task.isCancelled, let self else { return }
                detailsError = TransferQueueModel.vfsError(error)
                dropEndedEdits()
            }
        }
    }

    /// Off the main actor, because 100,000 items can be selected.
    private func summarise(_ tab: TabModel) {
        reading?.cancel()
        let (rows, names, location) = (tab.listing.rows, tab.selection.names, tab.location)
        let results = tab.showsResults
        reading = Task { [weak self] in
            let summary = await InspectorSummary.of(rows, names, in: location, areResults: results)
            guard !Task.isCancelled, let self else { return }
            content = .several(summary)
            dropEndedEdits()
            calculateIfWanted()
        }
    }

    // MARK: - Values

    /// The engine or the server answers. Without that the last values stay, and nothing can be changed.
    public var isConnected: Bool { tab.map { isConnected($0.location.fileSystem) } ?? false }

    private func isConnected(_ fileSystem: FileSystemID) -> Bool {
        guard let connection = fileSystem.connectionID else { return true }
        return connections?.states[connection] == .connected
    }

    private var capabilities: Capabilities? { tab?.showsResults == true ? itemCapabilities : tab?.capabilities }

    /// nil while it is not known, where there is none, and for items that have different ones.
    public var mode: UInt16? {
        if let mode = shownChanges(.permissions)?.permissions { return mode }
        return switch content {
        case .item(let item): item.entry?.permissions?.mode
        case .several(let summary): summary.mode
        case nil: nil
        }
    }

    /// Whether the flag exists, although the values can differ.
    public var canLock: Bool { tab?.location.fileSystem == .local && (content.map(\.isKnown) ?? false) }

    /// nil where there is no such flag, and for items of which only some are locked.
    public var isLocked: Bool? {
        guard tab?.location.fileSystem == .local else { return nil }
        if let isLocked = shownChanges(.locked)?.locked { return isLocked }
        return switch content {
        case .item(let item): item.entry?.isLocked
        case .several(let summary): summary.isLocked
        case nil: nil
        }
    }

    /// nil while they are not known, and for anything but one local item.
    public var tags: [String]? { shownChanges(.tags)?.tags ?? finder?.tags }

    private func shownChanges(_ field: InspectorField) -> AttributeChanges? {
        guard let edit = edits[field] else { return nil }
        if case .failed = edit.state { return nil }
        return edit.changes
    }

    public func isChanging(_ field: InspectorField) -> Bool {
        if case .running = edits[field]?.state { true } else { false }
    }

    /// Whether the last change of this field has failed, and why if that is known.
    public func failure(_ field: InspectorField) -> InspectorFailure? {
        if case .failed(let error) = edits[field]?.state { InspectorFailure(error: error) } else { nil }
    }

    public func canChange(_ field: InspectorField) -> Bool {
        // One change at a time: two jobs for the same field could end in the wrong order.
        guard window?.transfers != nil, isConnected, capabilities?.readOnly == false, !isChanging(field) else {
            return false
        }
        switch field {
        // A mode is set as a whole, so with different ones a change of one part would change the others too.
        case .permissions: return capabilities?.posixPermissions == true && mode != nil
        case .locked: return canLock
        case .tags:
            guard case .item(let item) = content else { return false }
            return tags != nil && item.entry?.kind != .symlink
        }
    }

    // MARK: - Changes

    /// Leaves the right to execute, and the special bits, as they are.
    public func setAccess(_ access: InspectorAccess, for who: InspectorAccess.Who) {
        guard let mode else { return }
        change(.permissions, AttributeChanges(permissions: access.applied(to: mode, for: who)))
    }

    public func setLocked(_ isLocked: Bool) { change(.locked, AttributeChanges(locked: isLocked)) }

    /// All the tags that the item is to have.
    public func setTags(_ tags: [String]) { change(.tags, AttributeChanges(tags: tags)) }

    private func change(_ field: InspectorField, _ changes: AttributeChanges) {
        guard canChange(field), let window, let transfers = window.transfers else { return }
        let targets: [Location]
        switch content {
        case .item(let item): targets = [item.location]
        case .several: targets = tab?.selectedLocations ?? []
        case nil: return
        }
        guard !targets.isEmpty else { return }
        let edit = Edit(changes: changes)
        edits[field] = edit
        Task {
            do {
                let job = try await transfers.submit(
                    JobSpec(operation: .setAttributes(targets: targets, changes: changes)), from: window.id)
                followed[job] = Followed(field: field, edit: edit.id)
                queueChanged()
                // A job that has left the queue by now gets no row, and without one nobody knows how it ended.
                await transfers.listed()
                if transfers.job(job) == nil, followed.removeValue(forKey: job) != nil { end(field, edit.id, .done) }
            } catch {
                end(field, edit.id, .failed(TransferQueueModel.vfsError(error)))
            }
        }
    }

    private func queueChanged() {
        guard let transfers = window?.transfers else { return }
        for (id, job) in followed {
            if let row = transfers.job(id)?.job {
                if row.state.isTerminal {
                    followed[id] = nil
                    end(job.field, job.edit, row.state == .completed ? .done : .failed(Self.error(of: row)))
                } else {
                    followed[id]?.hadRow = true
                }
            } else if job.hadRow {
                followed[id] = nil
                end(job.field, job.edit, .done)
            }
        }
    }

    private static func error(of job: Job) -> VFSError? {
        job.state == .cancelled ? .cancelled : job.summary?.frequentErrors.first?.error
    }

    /// Reads the item again in each case: a change that failed can have been made in part. Several items come with the
    /// listing, which the engine has read again after a job.
    private func end(_ field: InspectorField, _ id: UUID, _ state: Edit.State) {
        // The user looks at something else by now. The transfer panel has the job.
        guard edits[field]?.id == id else { return }
        if case .failed(.cancelled) = state { edits[field] = nil } else { edits[field]?.state = state }
        if case .item(let item) = content { read(item, after: .zero) }
    }

    /// Their values are now those that have been read.
    private func dropEndedEdits() {
        for (field, edit) in edits {
            if case .done = edit.state { edits[field] = nil }
        }
    }

    // MARK: - Folder sizes

    /// Of what is shown. nil while that is not known.
    public var size: InspectorSize? {
        let (files, folders): (UInt64?, [Location])
        switch content {
        case .item(let item):
            guard let entry = item.entry else { return nil }
            (files, folders) = entry.kind == .directory ? (nil, [item.location]) : (entry.size, [])
        case .several(let summary): (files, folders) = (summary.fileBytes, summary.folders)
        case nil: return nil
        }
        var size = InspectorSize(bytes: files, canCalculate: false)
        guard !folders.isEmpty else { return size }
        for folder in folders {
            switch sizes[folder] {
            case .measuring(let soFar):
                size.isCalculating = true
                size.add(soFar)
            case .known(let total): size.add(total)
            case .failed(let error):
                size.error = error
                size.canCalculate = true
            case nil: size.canCalculate = true
            }
        }
        size.canCalculate = size.canCalculate && !size.isCalculating && canMeasure
        return size
    }

    var canMeasure: Bool { window?.transfers != nil && isConnected }

    public var isCalculating: Bool { !measuring.isEmpty || !waiting.isEmpty }

    /// Of the folders that are shown, as far as their sizes are not known. Also right after the inspector has been opened.
    public func calculateSize() {
        update()
        wantsSize = true
        calculateIfWanted()
    }

    private func calculateIfWanted() {
        guard wantsSize, canMeasure else { return }
        let folders: [Location]
        switch content {
        case .item(let item):
            guard let entry = item.entry else { return }
            folders = entry.kind == .directory ? [item.location] : []
        case .several(let summary): folders = summary.folders
        case nil: return
        }
        wantsSize = false
        for folder in folders {
            switch sizes[folder] {
            case .known, .measuring: continue
            case .failed, nil: break
            }
            sizes[folder] = .measuring(nil)
            waiting.append(folder)
        }
        measureNext()
    }

    /// Stops the walks. The sizes that are known stay.
    public func cancelMeasuring() {
        waiting = []
        for task in measuring.values { task.cancel() }
        measuring = [:]
        let unfinished = sizes.filter { if case .measuring = $0.value { true } else { false } }
        for folder in unfinished.keys { sizes[folder] = nil }
    }

    /// All the folders that are shown are on one connection.
    private func measureNext() {
        guard let transfers = window?.transfers else { return }
        while measuring.count < Self.walks, !waiting.isEmpty {
            let folder = waiting.removeFirst()
            measuring[folder] = Task { [weak self] in
                var last: TreeSize?
                var end: FolderSize?
                do {
                    for try await size in transfers.measureTree(folder) {
                        guard !Task.isCancelled else { return }
                        last = size
                        self?.sizes[folder] = .measuring(size)
                    }
                    end = last.map(FolderSize.known)
                } catch {
                    end = .failed(TransferQueueModel.vfsError(error))
                }
                guard !Task.isCancelled, let self else { return }
                sizes[folder] = end
                measuring[folder] = nil
                measureNext()
            }
        }
    }

    /// Of everything that is in the folder, and of the folders that it is in. A walk that is under way goes on.
    private func dropSizes(around folder: Location) {
        for (location, size) in sizes where location.isWithin(folder) || folder.isWithin(location) {
            if case .measuring = size { continue }
            sizes[location] = nil
        }
    }
}

extension Entry {
    fileprivate func named(_ name: FileName?) -> Entry {
        Entry(
            name: name ?? self.name, kind: kind, size: size, modified: modified, created: created,
            permissions: permissions, symlinkTarget: symlinkTarget, isHidden: isHidden,
            backendSpecific: backendSpecific)
    }
}
