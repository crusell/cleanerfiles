import EngineProtocol
import Foundation
import LocalFS
import Observation
import VFS

/// The commands of a window that change files (ui.md section 1.5). Each submits one job and changes nothing itself. What
/// a command acts on is fixed when it starts, whatever is selected or shown later.
@MainActor @Observable public final class FileCommandsModel {
    /// From the String Catalog of AppUI. English defaults, for tests.
    @ObservationIgnored public var names = NewItemNames()
    /// The oldest one that waits for an answer.
    public var prompt: FileCommandPrompt? { prompts.first }
    private var prompts: [FileCommandPrompt] = []
    /// The open editor. At most one per window.
    public private(set) var rename: RenameEdit?
    /// The tab of `rename`.
    @ObservationIgnored private weak var editedTab: TabModel?
    /// The edits whose typed name is being turned into a file name. One that is no longer here was cancelled.
    @ObservationIgnored private var committing: Set<RenameEdit.ID> = []

    /// A rename, a new folder or a new file, until its row has been dealt with.
    private struct Change {
        enum Kind: Equatable {
            case rename(from: FileName)
            case newFolder, newFile
        }

        let kind: Kind
        weak var tab: TabModel?
        let visit: Int  // `TabModel.visit`
        let folder: Location
        /// Of the item after the job.
        var name: FileName
        /// The job has succeeded, and the row may still be to come.
        var isDone = false
    }
    private var changes: [UUID: Change] = [:]

    /// A job whose end matters here.
    struct Followed {
        let operation: JobSpec.Operation
        let failure: FileCommandFailure
        let change: UUID?
        /// Without this a job whose row is still to come would count as removed.
        var hadRow = false
        let onEnd: (@MainActor (Job?) -> Void)?
    }
    @ObservationIgnored var followed: [JobID: Followed] = [:]
    /// Those of `followed` whose row was to come when the queue could not be read.
    @ObservationIgnored private var missed: Set<JobID> = []

    @ObservationIgnored weak var window: WindowModel?
    @ObservationIgnored let transfers: TransferQueueModel?
    /// nil for a file system that is not known.
    @ObservationIgnored package var fileSystem: (FileSystemID) -> (any FileSystem)? = { _ in nil }
    /// Whether all these items and this folder are on one volume. Settable for tests.
    @ObservationIgnored package var isOneVolume: @Sendable ([VFSPath], VFSPath) async -> Bool = areOnOneVolume
    /// Of the mounted volumes.
    @ObservationIgnored package var mountPoints: () -> Set<VFSPath> = { [] }
    /// Whether the file system can be used now.
    @ObservationIgnored package var isConnected: (FileSystemID) -> Bool = { $0 == .local }

    @ObservationIgnored var lastHover: Hover?
    /// Those of the last hover.
    @ObservationIgnored var hoverMountPoints: Set<VFSPath>?
    /// Of the folders that a drag has been over. An empty one has been asked for.
    @ObservationIgnored var hoverCapabilities: [Location: Capabilities?] = [:]
    /// Another one means that an answer comes too late.
    @ObservationIgnored var hoverRound = 0

    init(transfers: TransferQueueModel?) {
        self.transfers = transfers
        transfers?.observe(self) { [weak self] in self?.queueChanged($0) }
    }

    // MARK: - Commands

    /// On the active pane. `WindowModel.state(of:)` has said that the command is enabled.
    func perform(_ command: Command) {
        guard let window else { return }
        let tab = window.pane(window.activePane).currentTab
        switch command {
        case .newFolder: return create(.newFolder, in: tab)
        case .newFile: return create(.newFile, in: tab)
        case .rename: return openRename(in: tab)
        case .paste, .moveItemHere:
            return paste(in: tab.location, from: window.pasteboard, moves: command == .moveItemHere)
        default: break
        }

        let items = tab.selectedLocations
        guard !items.isEmpty else { return }
        let sources = items.map { SourceRef(location: $0) }
        let destination = window.pane(window.activePane.other).currentTab.location
        switch command {
        case .copyToOtherPane:
            submit(.copy(sources: sources, destinationDirectory: destination), for: .copy)
        case .moveToOtherPane:
            Task {
                // Between volumes the engine copies and deletes, and folders would lose what the copy does not have
                // (local-files.md section 5.2).
                guard await isOneVolume(items.map(\.path), destination.path) else { return show(.moveNeedsOneVolume) }
                submit(.move(sources: sources, destinationDirectory: destination), for: .move)
            }
        case .duplicate:
            submit(.copy(sources: sources, destinationDirectory: tab.location), .keepBoth, for: .duplicate)
        case .trashOrDelete:
            if tab.movesToTrash {
                submit(.trash(targets: items), for: .trash)
            } else {
                confirmDelete(of: items, .permanent)
            }
        case .deleteImmediately: confirmDelete(of: items, .immediately)
        case .copy, .cut: copy(items, from: window, isCut: command == .cut)
        case .copyPath: window.pasteboard.write(text: items.map(\.path.typed).joined(separator: "\n"))
        default: break
        }
    }

    /// The only way of a command to the engine. The transfer panel says more about why it does not take a job.
    ///
    /// Without `policy` the setting decides what happens when a file exists.
    ///
    /// A failure has already been shown, unless there is no engine. After some of them the engine has the job all the same.
    /// `onEnd` is called once for a job that the engine has taken: as it is at the end, or with nil when nobody
    /// knows how it ended.
    @discardableResult func submit(
        _ operation: JobSpec.Operation, _ policy: ConflictPolicy? = nil, origin: JobSpec.Origin = .user,
        for failure: FileCommandFailure, change: UUID? = nil, destinationIsHeld: Bool? = nil,
        onEnd: (@MainActor (Job?) -> Void)? = nil
    ) -> Task<Result<JobID, VFSError>, Never> {
        let id = window?.id
        let spec = (window?.settings ?? SettingsModel()).spec(
            operation, policy: policy, origin: origin, destinationIsHeld: destinationIsHeld)
        return Task {
            guard let transfers else { return .failure(.unsupported(operation: "submit")) }
            do {
                let job = try await transfers.submit(spec, from: id)
                followed[job] = Followed(operation: operation, failure: failure, change: change, onEnd: onEnd)
                queueChanged(.jobs([job]))
                Task { await expectRow(of: job) }
                return .success(job)
            } catch {
                let error = TransferQueueModel.vfsError(error)
                if let change { changes[change] = nil }
                show(failure, error)
                window?.bottomPanel.tab = .transfers
                // Finds out whether the queue can be read at all.
                Task { await transfers.load() }
                return .failure(error)
            }
        }
    }

    /// A job that has left the queue by now gets no row, and without one nobody knows how it ended.
    private func expectRow(of id: JobID) async {
        guard let transfers else { return }
        await transfers.listed()
        guard transfers.job(id) == nil, let job = followed[id] else { return }
        if transfers.isOutOfReach {
            // It can still be there.
            missed.insert(id)
            if let change = job.change { changes[change] = nil }
        } else {
            lose(id)
        }
    }

    // MARK: - Prompts

    /// Submits the delete of a confirmation. Does nothing for a prompt that is not the shown one, or for a failure.
    public func confirm(_ id: FileCommandPrompt.ID) {
        guard let prompt, prompt.id == id, case .confirmDelete = prompt.kind else { return }
        prompts.removeFirst()
        submit(.delete(targets: prompt.targets), for: .delete)
    }

    public func dismiss(_ id: FileCommandPrompt.ID) {
        prompts.removeAll { $0.id == id }
    }

    private func confirmDelete(of targets: [Location], _ reason: FileCommandPrompt.DeleteReason) {
        let names = targets.map(\.path.name)
        show(.confirmDelete(names: names, reason: reason), targets)
    }

    /// Once until it is dismissed: the items of a drag to another app are jobs of their own, and can fail together.
    func show(_ failure: FileCommandFailure, _ error: VFSError) {
        let kind = FileCommandPrompt.Kind.failed(failure, error)
        if error != .cancelled, !prompts.contains(where: { $0.kind == kind }) { show(kind) }
    }

    func show(_ kind: FileCommandPrompt.Kind, _ targets: [Location] = []) {
        prompts.append(FileCommandPrompt(id: UUID(), kind: kind, targets: targets))
    }

    // MARK: - Rename

    /// Not while a committed name is being made: a right click that commits one opens a menu at once.
    var isEditingName: Bool { rename.map { !committing.contains($0.id) } ?? false }

    private func openRename(in tab: TabModel) {
        guard !isEditingName, let entry = tab.selectedEntry else { return }
        let edit = RenameEdit(
            id: UUID(), tab: ObjectIdentifier(tab), visit: tab.visit, folder: tab.location, name: entry.name,
            isFolder: entry.isFolder)
        rename = edit
        editedTab = tab
        followTab(of: edit.id)
    }

    /// Ends the edit when its tab navigates or is closed.
    private func followTab(of id: RenameEdit.ID) {
        guard let edit = rename, edit.id == id else { return }
        guard shows(edit) else {
            rename = nil
            return
        }
        track(for: self) {
            _ = (editedTab?.visit, window?.panes.first.tabs.count, window?.panes.second.tabs.count)
        } onChange: { model in
            Task { [weak model] in model?.followTab(of: id) }
        }
    }

    /// Whether the folder of the edit is still that of its tab.
    private func shows(_ edit: RenameEdit) -> Bool {
        guard let editedTab, let panes = window?.panes, editedTab.visit == edit.visit else { return false }
        return (panes.first.tabs + panes.second.tabs).contains { $0 === editedTab }
    }

    /// Return, or a click elsewhere. Closes the editor, or sets `rename.problem` and keeps it open.
    package func commitRename(_ text: String) {
        guard let edit = rename, !committing.contains(edit.id) else { return }
        guard shows(edit), let tab = editedTab, !text.utf8.elementsEqual(edit.name.display.utf8) else {
            rename = nil
            return
        }
        rename?.problem = nil
        if let problem = problem(with: text, in: tab, for: edit) {
            rename?.problem = problem
            return
        }
        committing.insert(edit.id)
        Task {
            let result = await makeName(text, in: edit.folder)
            // Esc.
            guard committing.remove(edit.id) != nil else { return }
            switch result {
            case .failure(.nameInvalid(let name)): refuse(edit, .notAllowed, .nameInvalid(name))
            case .failure(let error):
                close(edit)
                show(.rename, error)
            case .success(let path):
                let name = path.components[path.components.count - 1]
                // After a navigation the rows are those of another folder, and the engine alone compares.
                if tab.visit == edit.visit, isTaken(name.display, in: tab, by: edit) {
                    return refuse(edit, .exists, .alreadyExists(path))
                }
                close(edit)
                guard name != edit.name else { return }
                let change = UUID()
                changes[change] = Change(
                    kind: .rename(from: edit.name), tab: tab, visit: edit.visit, folder: edit.folder, name: name)
                submit(
                    .renameBatch(directory: edit.folder, renames: [RenamePair(from: edit.name, to: name)]),
                    for: .rename, change: change)
            }
        }
    }

    private func problem(with text: String, in tab: TabModel, for edit: RenameEdit) -> RenameProblem? {
        if text.isEmpty { return .empty }
        // By bytes, because a slash with a combining mark after it is another character.
        if text.utf8.contains(UInt8(ascii: "/")) { return .hasSlash }
        if text.utf8.contains(0) { return .hasNull }
        return isTaken(text, in: tab, by: edit) ? .exists : nil
    }

    package func cancelRename() {
        guard let edit = rename else { return }
        committing.remove(edit.id)
        rename = nil
    }

    /// In the editor, or in a prompt if that has gone since.
    private func refuse(_ edit: RenameEdit, _ problem: RenameProblem, _ error: VFSError) {
        if rename?.id == edit.id { rename?.problem = problem } else { show(.rename, error) }
    }

    private func close(_ edit: RenameEdit) {
        if rename?.id == edit.id { rename = nil }
    }

    /// Whether another item of the folder has the name, shown or not.
    private func isTaken(_ text: String, in tab: TabModel, by edit: RenameEdit) -> Bool {
        let comparison = NameComparison(tab.capabilities)
        let key = comparison.key(text)
        return tab.listing.entries.contains { $0.name != edit.name && comparison.key($0.name.display) == key }
    }

    /// The path of an item with this name in the folder.
    private func makeName(_ text: String, in folder: Location) async -> Result<VFSPath, VFSError> {
        guard let fileSystem = fileSystem(folder.fileSystem) else {
            return .failure(.unsupported(operation: "makeName"))
        }
        do {
            return .success(try folder.path.appending(await fileSystem.makeName(text)))
        } catch {
            return .failure(TransferQueueModel.vfsError(error))
        }
    }

    /// The items of the folder whose rename is under way: their rows have the spinner.
    package func namesInRename(in folder: Location) -> Set<FileName> {
        Set(
            changes.values.compactMap { change in
                guard !change.isDone, change.folder == folder, case .rename(let name) = change.kind else { return nil }
                return name
            })
    }

    // MARK: - New items

    /// With the first name that is free, numbered as the engine does for Keep Both. The engine refuses one that is taken
    /// by the time it gets there.
    private func create(_ kind: Change.Kind, in tab: TabModel) {
        let folder = tab.location
        let isFolder = kind == .newFolder
        let base = isFolder ? names.folder : names.file
        let comparison = NameComparison(tab.capabilities)
        let underWay = changes.values.filter { $0.folder == folder }.map(\.name)
        let taken = Set((tab.listing.entries.lazy.map(\.name) + underWay).map { comparison.key($0.display) })
        var (text, number) = (base, 2)
        while taken.contains(comparison.key(text)) {
            text = "\(base) \(number)"
            number += 1
        }
        let id = UUID()
        changes[id] = Change(
            kind: kind, tab: tab, visit: tab.visit, folder: folder, name: FileName(raw: Data(text.utf8)))
        let failure = isFolder ? FileCommandFailure.newFolder : .newFile
        Task {
            switch await makeName(text, in: folder) {
            case .failure(let error):
                changes[id] = nil
                show(failure, error)
            case .success(let path):
                changes[id]?.name = path.components[path.components.count - 1]
                let place = Location(fileSystem: folder.fileSystem, path: path)
                submit(
                    isFolder ? .makeDirectory(at: place) : .createFile(at: place), .keepBoth, for: failure, change: id)
            }
        }
    }

    // MARK: - After a job

    /// There can be thousands of jobs here after a drag out of the app, so only those of the change are looked at.
    private func queueChanged(_ change: TransferChange) {
        guard let transfers, !followed.isEmpty else { return }
        let changed: [JobID]
        switch change {
        case .jobs(let ids): changed = Array(ids.union(missed))
        case .items: return
        case .structure, .problem: changed = Array(followed.keys)
        }
        for id in changed {
            // What is told of an end can submit another job and so come here again.
            guard let job = followed[id] else { continue }
            if let row = transfers.job(id) {
                if row.job.state.isTerminal {
                    followed[id] = nil
                    missed.remove(id)
                    ended(job, row.job)
                } else {
                    followed[id]?.hadRow = true
                }
            } else if job.hadRow || missed.contains(id) && !transfers.isOutOfReach {
                lose(id)
            }
        }
    }

    /// The job has been removed, and nobody knows how it ended.
    private func lose(_ id: JobID) {
        guard let job = followed.removeValue(forKey: id) else { return }
        missed.remove(id)
        if let change = job.change { changes[change] = nil }
        job.onEnd?(nil)
    }

    private func ended(_ followed: Followed, _ job: Job) {
        defer { followed.onEnd?(job) }
        let hasFailed = job.state == .failed || job.state == .completedWithErrors
        if case .trash(let targets) = followed.operation, hasFailed {
            Task { await askToDelete(targets, notTrashedBy: job.id) }
        }
        // Every other job has its row in the transfer panel, which says what has failed.
        guard let change = followed.change else { return }
        if job.state == .completed, job.counters.itemsSkipped == 0 {
            // Under the name asked for: a rename or a new item whose name is taken fails.
            changes[change]?.isDone = true
            dealWithRows()
        } else {
            changes[change] = nil
            if hasFailed {
                show(followed.failure, job.summary?.frequentErrors.first?.error ?? Self.unknownError)
            }
        }
    }

    private static let unknownError = VFSError.other(
        domain: "AppCore", code: 1, message: "The job failed and gave no reason.")

    /// Offers to delete those items whose volume has no Trash (local-files.md section 5.6).
    private func askToDelete(_ targets: [Location], notTrashedBy job: JobID) async {
        // Without the items the row of the job says that it has failed.
        guard let items = try? await transfers?.allItems(of: job) else { return }
        let refused = Set(
            items.filter { $0.state == .failed && $0.lastError == .unsupported(operation: "trash") }.map(\.source))
        let notTrashed = targets.filter(refused.contains)
        if !notTrashed.isEmpty { confirmDelete(of: notTrashed, .notTrashed) }
    }

    /// The rows of the tab's folder have changed.
    func listingChanged(in tab: TabModel) {
        if let edit = rename, tab === editedTab, tab.visit == edit.visit, tab.listing.state == .loaded,
            !tab.listing.isRefreshing, tab.listing.rows.indexByName[edit.name] == nil
        {
            rename = nil
        }
        dealWithRows()
    }

    /// Selects what the jobs have made or renamed, once it is listed.
    private func dealWithRows() {
        for (id, change) in changes where change.isDone {
            guard let tab = change.tab, tab.visit == change.visit else {
                changes[id] = nil
                continue
            }
            let rows = tab.listing.rows
            guard let index = rows.indexByName[change.name] else { continue }
            changes[id] = nil
            // A filter can leave it out, and a name with a dot hides it.
            guard rows.order.contains(index) else { continue }
            // The view drops the old name from the selection when its row goes.
            if case .rename(let old) = change.kind, !tab.selection.names.isSubset(of: [old]) || tab.isAtParentRow {
                continue
            }
            tab.selection.select(change.name)
            // An editor in a pane that is not active would take the keys from the other one.
            if change.kind == .newFolder, let window, window.pane(window.activePane).currentTab === tab {
                openRename(in: tab)
            }
        }
    }
}
