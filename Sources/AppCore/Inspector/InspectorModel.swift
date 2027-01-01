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
    }

    /// The shown value is the one asked for until the job has ended.
    private struct Edit {
        enum State: Equatable {
            case running, done
            case failed(VFSError?)
        }

        let id = UUID()
        let field: InspectorField
        let targets: Set<Location>
        let changes: AttributeChanges
        /// nil until the queue has been read with it.
        var job: JobID?
        var state = State.running
    }

    /// What is shown, and whether it is still the same.
    private struct Subject: Equatable {
        let tab: ObjectIdentifier
        let visit: Int
        let names: Set<FileName>
    }

    public private(set) var content: Content?
    /// Several items are being added up, so `content` is still nil.
    public private(set) var isSummarising = false
    /// When the values were last read. They stay without a connection.
    public private(set) var readAt: Date?
    /// Why the values that are not in the listing are missing.
    public private(set) var detailsError: VFSError?
    private var readTags: [String]?
    /// The sizes were asked for before it was known what is shown.
    private var wantsSize = false
    /// Those that run stay when something else is shown.
    private var edits: [Edit] = []
    /// Only of a single result, which can lie on another volume than the folder of its tab.
    private var itemCapabilities: Capabilities?

    @ObservationIgnored private weak var window: WindowModel?
    @ObservationIgnored private let services: FolderServices
    @ObservationIgnored private let connections: ConnectionStates?
    /// An arrow key that is held down passes items faster than this, and nothing is read for them.
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private var subject: Subject?
    @ObservationIgnored private var wasConnected = true
    /// The entry of the shown item as the listing has it.
    @ObservationIgnored private var listed: Entry?
    /// Whoever has the sizes that this window waits for. It outlives the window.
    @ObservationIgnored private var measuringSizes: FolderSizes?
    @ObservationIgnored private var reading: Task<Void, Never>?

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
        measuringSizes?.cancel(for: ObjectIdentifier(self))
    }

    private var tab: TabModel? { window.map { $0.pane($0.activePane).currentTab } }

    // MARK: - Following the window

    private func follow() {
        track(for: self) {
            guard let window, let tab else { return }
            _ = (window.showsInspector, tab.visit, tab.selection.names, isConnected)
        } onChange: { model in
            Task { [weak model] in model?.follow() }
        }
        update()
    }

    /// The rows of a tab's folder have changed, or are about to.
    func listingChanged(in tab: TabModel) {
        if tab === self.tab { update(rowsChanged: true) }
    }

    private func update(rowsChanged: Bool = false) {
        guard let window, let tab, window.showsInspector else {
            guard subject != nil else { return }
            subject = nil
            content = nil
            reading?.cancel()
            isSummarising = false
            cancelMeasuring()
            return
        }
        let new = Subject(tab: ObjectIdentifier(tab), visit: tab.visit, names: tab.selection.names)
        let isConnected = isConnected
        let isBack = isConnected && !wasConnected
        wasConnected = isConnected
        if !isConnected { cancelMeasuring() }
        if new != subject {
            subject = new
            content = nil
            listed = nil
            readTags = nil
            readAt = nil
            detailsError = nil
            itemCapabilities = nil
            edits.removeAll { $0.state != .running }
            cancelMeasuring()
        } else if content != nil, !isBack, !rowsChanged {
            return
        }
        isSummarising = false
        if new.names.count > 1 { summarise(tab) } else { showItem(of: tab) }
    }

    /// Each batch of a long listing would start the reading anew, which then waits for the end.
    private func isSettled(_ tab: TabModel) -> Bool {
        switch tab.listing.state {
        case .idle, .loading, .partial: false
        // The folder itself can have values although it cannot be listed.
        case .loaded, .error, .disconnected: !tab.listing.isRefreshing
        }
    }

    private func showItem(of tab: TabModel) {
        let folder = tab.location
        if tab.selection.names.isEmpty {
            let item = InspectorItem(location: folder, entry: nil)
            // Its values stay until they have been read again.
            if content == nil { content = .item(item) } else if !isSettled(tab) { return }
            read(item, isFolderOfTab: true)
        } else if let entry = tab.selectedEntry, let path = tab.path(of: entry) {
            let item = InspectorItem(
                location: Location(fileSystem: folder.fileSystem, path: path), entry: entry,
                isLink: entry.kind == .symlink)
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
            reading?.cancel()
            content = nil
            listed = nil
        }
    }

    /// The values that the listing does not have, and those of the folder itself.
    private func read(_ item: InspectorItem, isFolderOfTab: Bool = false, after pause: Duration? = nil) {
        reading?.cancel()
        guard isConnected, let fileSystem = services.fileSystem(item.location.fileSystem) else { return }
        let needsCapabilities = tab?.showsResults == true && itemCapabilities == nil
        let wait = pause ?? self.pause
        reading = Task { [weak self, services] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            do {
                var location = item.location
                var entry = try await fileSystem.stat(location.path, followSymlinks: false)
                var isLink = entry.kind == .symlink
                // A tab shows where a link leads to. On a server only its values are known, and not its place.
                if isLink, isFolderOfTab {
                    if location.fileSystem == .local {
                        location = Location(fileSystem: .local, path: await services.realPath(location.path))
                        isLink = false
                    }
                    entry = try await fileSystem.stat(location.path, followSymlinks: true)
                }
                let tags = location.fileSystem == .local ? try? await services.tags(location.path) : nil
                let capabilities = needsCapabilities ? try? await fileSystem.capabilities(at: location.path) : nil
                guard !Task.isCancelled, let self else { return }
                // The name of the listing stays: that of a result has the way to it in it.
                if let name = item.entry?.name { entry = entry.named(name) }
                content = .item(InspectorItem(location: location, entry: entry, isLink: isLink))
                if location != item.location { window?.folderSizes?.add(item.location, at: location) }
                readTags = tags
                readAt = .now
                detailsError = nil
                if let capabilities { itemCapabilities = capabilities }
                dropEndedEdits()
                calculateIfWanted()
            } catch {
                guard !Task.isCancelled, let self else { return }
                detailsError = TransferQueueModel.vfsError(error)
                wantsSize = false
                dropEndedEdits()
            }
        }
    }

    /// Off the main actor, because 100,000 items can be selected.
    private func summarise(_ tab: TabModel) {
        let isSettled = isSettled(tab)
        if content != nil, !isSettled { return }
        reading?.cancel()
        let (rows, names, location) = (tab.listing.rows, tab.selection.names, tab.location)
        let results = tab.showsResults ? services.fileSystem(location.fileSystem) : nil
        isSummarising = content == nil
        reading = Task { [weak self] in
            let summary = await InspectorSummary.of(rows, names, in: location, results: results)
            guard !Task.isCancelled, let self else { return }
            isSummarising = false
            content = summary.map(Content.several)
            readAt = .now
            if isSettled { dropEndedEdits() }
            calculateIfWanted()
        }
    }

    // MARK: - Values

    /// The engine or the server answers. Without that the last values stay, and nothing can be changed.
    public var isConnected: Bool {
        guard let fileSystem = tab?.location.fileSystem else { return false }
        return fileSystem.connectionID == nil || connections?.isConnected(fileSystem) == true
    }

    /// For several results those of the folder that was searched: each could be on a volume of its own, and the job says
    /// what it cannot do.
    private var capabilities: Capabilities? { itemCapabilities ?? tab?.capabilities }

    private var isLocal: Bool { tab?.location.fileSystem == .local }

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
    public var canLock: Bool {
        guard isLocal else { return false }
        return switch content {
        case .item(let item): item.entry != nil
        case .several: true
        case nil: false
        }
    }

    /// nil where there is no such flag, and for items of which only some are locked.
    public var isLocked: Bool? {
        guard isLocal else { return nil }
        if let isLocked = shownChanges(.locked)?.locked { return isLocked }
        return switch content {
        case .item(let item): item.entry?.isLocked
        case .several(let summary): summary.isLocked
        case nil: nil
        }
    }

    /// nil while they are not known, and for anything but one local item.
    public var tags: [String]? { shownChanges(.tags)?.tags ?? readTags }

    private func shownChanges(_ field: InspectorField) -> AttributeChanges? {
        guard let edit = edit(field) else { return nil }
        if case .failed = edit.state { return nil }
        return edit.changes
    }

    /// What is changed when a control is used.
    private var targets: [Location] {
        switch content {
        case .item(let item): [item.location]
        case .several(let summary): summary.locations
        case nil: []
        }
    }

    /// The last change of everything that is shown.
    private func edit(_ field: InspectorField) -> Edit? {
        guard !edits.isEmpty, content != nil else { return nil }
        return edits.last { $0.field == field && targets.allSatisfy($0.targets.contains) }
    }

    public func isChanging(_ field: InspectorField) -> Bool { edit(field)?.state == .running }

    /// Whether the last change of this field has failed, and why if that is known.
    public func failure(_ field: InspectorField) -> InspectorFailure? {
        if case .failed(let error) = edit(field)?.state { InspectorFailure(error: error) } else { nil }
    }

    public func canChange(_ field: InspectorField) -> Bool {
        guard window?.transfers != nil, isConnected, capabilities?.readOnly == false else { return false }
        // One change at a time: two jobs for the same field of an item could end in the wrong order.
        let isBusy = edits.contains { edit in
            edit.field == field && edit.state == .running && targets.contains(where: edit.targets.contains)
        }
        if isBusy { return false }
        switch field {
        // A mode is set as a whole, so with different ones a change of one part would change the others too.
        case .permissions: return capabilities?.posixPermissions == true && mode != nil && !hasLinksOnServer
        case .locked: return canLock
        case .tags:
            guard case .item(let item) = content else { return false }
            return tags != nil && !item.isLink
        }
    }

    /// A server can change the mode of the item that a symlink leads to.
    private var hasLinksOnServer: Bool {
        guard !isLocal else { return false }
        return switch content {
        case .item(let item): item.isLink
        case .several(let summary): summary.hasLinks
        case nil: false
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
        let targets = targets
        let edit = Edit(field: field, targets: Set(targets), changes: changes)
        edits.removeAll { $0.field == field && $0.state != .running }
        edits.append(edit)
        Task {
            do {
                let job = try await transfers.submit(
                    JobSpec(operation: .setAttributes(targets: targets, changes: changes)), from: window.id)
                // From then on a job without a row has left the queue.
                await transfers.listed()
                if let index = edits.firstIndex(where: { $0.id == edit.id }) { edits[index].job = job }
                queueChanged()
            } catch {
                end(edit.id, .failed(TransferQueueModel.vfsError(error)))
            }
        }
    }

    private func queueChanged() {
        guard let transfers = window?.transfers else { return }
        for edit in edits where edit.state == .running {
            guard let id = edit.job else { continue }
            if let job = transfers.job(id)?.job {
                if job.state.isTerminal { end(edit.id, job.state == .completed ? .done : .failed(Self.error(of: job))) }
            } else if transfers.isListRead {
                // Nobody knows how it ended. The values that are read next say it.
                end(edit.id, .done)
            }
        }
    }

    private static func error(of job: Job) -> VFSError? {
        job.state == .cancelled ? .cancelled : job.summary?.frequentErrors.first?.error
    }

    /// Reads the item again in each case: a change that failed can have been made in part. Several items come with the
    /// listing, which is read again after a job.
    private func end(_ id: UUID, _ state: Edit.State) {
        guard let index = edits.firstIndex(where: { $0.id == id }) else { return }
        edits[index].state = state
        let isShown = content != nil && targets.allSatisfy(edits[index].targets.contains)
        // When the user looks at something else by now, the transfer panel has the job.
        if state == .failed(.cancelled) || !isShown { edits.remove(at: index) }
        guard isShown else { return }
        if case .item(let item) = content {
            read(item, isFolderOfTab: subject?.names.isEmpty == true, after: .zero)
        } else if let tab, tab.showsResults {
            summarise(tab)
        }
    }

    /// Their values are now those that have been read.
    private func dropEndedEdits() { edits.removeAll { $0.state == .done } }

    // MARK: - Folder sizes

    /// The sizes that are known, and the folders whose sizes have to be calculated. nil while that is not known.
    private var measurable: (files: UInt64?, folders: [Location])? {
        switch content {
        case .item(let item):
            // The engine measures a link itself and not the folder that it leads to.
            item.entry.map { $0.kind == .directory ? (nil, item.isLink ? [] : [item.location]) : ($0.size, []) }
        case .several(let summary): (summary.fileBytes, summary.folders)
        case nil: nil
        }
    }

    /// Of what is shown. nil while that is not known.
    public var size: InspectorSize? {
        guard let (files, folders) = measurable else { return nil }
        var size = InspectorSize(bytes: files, canCalculate: false)
        guard !folders.isEmpty else { return size }
        let sizes = window?.folderSizes?.sizes ?? [:]
        for folder in folders {
            switch sizes[folder] {
            case .measuring(let soFar):
                size.isCalculating = true
                size.add(soFar)
            case .known(let total): size.add(total)
            case .outdated(let total):
                size.add(total)
                size.canCalculate = true
            case .failed(let error):
                size.error = error
                size.canCalculate = true
            case nil: size.canCalculate = true
            }
        }
        size.canCalculate = size.canCalculate && !size.isCalculating && canMeasure
        return size
    }

    private var canMeasure: Bool { window?.folderSizes != nil && isConnected }

    public var isCalculating: Bool {
        wantsSize || window?.folderSizes?.isCalculating(for: ObjectIdentifier(self)) == true
    }

    /// Of the folders that are shown, as far as their sizes are not known. Also right after the inspector has been opened.
    public func calculateSize() {
        update()
        wantsSize = true
        calculateIfWanted()
    }

    private func calculateIfWanted() {
        guard wantsSize, canMeasure, let measurable else { return }
        wantsSize = false
        measuringSizes = window?.folderSizes
        measuringSizes?.calculate(measurable.folders, for: ObjectIdentifier(self))
    }

    func cancelMeasuring() {
        wantsSize = false
        measuringSizes?.cancel(for: ObjectIdentifier(self))
    }
}
