import EngineProtocol
import Foundation
import Observation
import VFS

/// The commands of a window that change files (ui.md section 1.5). Each submits one job and changes nothing itself. What
/// a command acts on is fixed when it starts, whatever is selected or shown later.
@MainActor @Observable public final class FileCommandsModel {
    /// From the String Catalog of AppUI. English defaults, for tests.
    @ObservationIgnored public var names = NewItemNames()
    /// The oldest one that waits for an answer.
    public var prompt: FileCommandPrompt? { prompts.first?.prompt }
    /// `targets`: what a confirmation deletes.
    private var prompts: [(prompt: FileCommandPrompt, targets: [Location])] = []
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
    private struct Followed {
        let operation: JobSpec.Operation
        let failure: FileCommandFailure
        let change: UUID?
        /// Without this a job whose row is still to come would count as removed.
        var hadRow = false
    }
    @ObservationIgnored private var followed: [JobID: Followed] = [:]

    @ObservationIgnored weak var window: WindowModel?
    @ObservationIgnored private let transfers: TransferQueueModel?
    /// nil for a file system that is not known.
    @ObservationIgnored package var fileSystem: (FileSystemID) -> (any FileSystem)? = { _ in nil }
    /// Whether all these items and this folder are on one volume. Settable for tests.
    @ObservationIgnored package var isOneVolume: @Sendable ([VFSPath], VFSPath) async -> Bool = areOnOneVolume

    init(transfers: TransferQueueModel?) {
        self.transfers = transfers
        transfers?.observe(self) { [weak self] _ in self?.queueChanged() }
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
        default: break
        }

        let items = tab.selectedEntries.compactMap(tab.path(of:)).map {
            Location(fileSystem: tab.location.fileSystem, path: $0)
        }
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
        default: break
        }
    }

    /// The only way of a command to the engine. The transfer panel says more about why it does not take a job.
    private func submit(
        _ operation: JobSpec.Operation, _ policy: ConflictPolicy = .ask, for failure: FileCommandFailure,
        change: UUID? = nil
    ) {
        guard let transfers else { return }
        let id = window?.id
        Task {
            do {
                let job = try await transfers.submit(JobSpec(operation: operation, conflictPolicy: policy), from: id)
                followed[job] = Followed(operation: operation, failure: failure, change: change)
                queueChanged()
                // A job that has left the queue by now gets no row, and without one nobody knows how it ended.
                await transfers.listed()
                if let change, transfers.job(job) == nil, followed[job] != nil { changes[change] = nil }
            } catch {
                if let change { changes[change] = nil }
                show(failure, TransferQueueModel.vfsError(error))
                window?.bottomPanel.tab = .transfers
                // Finds out whether the queue can be read at all.
                await transfers.load()
            }
        }
    }

    // MARK: - Prompts

    /// Submits the delete of a confirmation. Does nothing for a prompt that is not the shown one, or for a failure.
    public func confirm(_ id: FileCommandPrompt.ID) {
        guard let (prompt, targets) = prompts.first, prompt.id == id, case .confirmDelete = prompt.kind else { return }
        prompts.removeFirst()
        submit(.delete(targets: targets), for: .delete)
    }

    public func dismiss(_ id: FileCommandPrompt.ID) {
        prompts.removeAll { $0.prompt.id == id }
    }

    private func confirmDelete(of targets: [Location], _ reason: FileCommandPrompt.DeleteReason) {
        let names = targets.map { $0.path.components.last?.display ?? "/" }
        show(.confirmDelete(names: names, reason: reason), targets)
    }

    private func show(_ failure: FileCommandFailure, _ error: VFSError) {
        if error != .cancelled { show(.failed(failure, error)) }
    }

    private func show(_ kind: FileCommandPrompt.Kind, _ targets: [Location] = []) {
        prompts.append((FileCommandPrompt(id: UUID(), kind: kind), targets))
    }

    // MARK: - Rename

    private func openRename(in tab: TabModel) {
        guard rename == nil, let entry = tab.selectedEntry else { return }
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

    /// Whether a rename of this item is under way: its row has the spinner.
    package func isRenaming(_ name: FileName, in folder: Location) -> Bool {
        changes.values.contains { !$0.isDone && $0.kind == .rename(from: name) && $0.folder == folder }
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

    private func queueChanged() {
        guard let transfers, !followed.isEmpty else { return }
        for (id, job) in followed {
            if let row = transfers.job(id) {
                if row.job.state.isTerminal {
                    followed[id] = nil
                    ended(job, row.job)
                } else {
                    followed[id]?.hadRow = true
                }
            } else if job.hadRow {
                // Removed, and nobody knows how it ended.
                followed[id] = nil
                if let change = job.change { changes[change] = nil }
            }
        }
    }

    private func ended(_ followed: Followed, _ job: Job) {
        let hasFailed = job.state == .failed || job.state == .completedWithErrors
        if case .trash(let targets) = followed.operation, hasFailed {
            Task { await askToDelete(targets, notTrashedBy: job.id) }
        }
        // Every other job has its row in the transfer panel, which says what has failed.
        guard let change = followed.change else { return }
        if job.state == .completed, job.counters.itemsSkipped == 0 {
            Task { await succeeded(change, job.id) }
        } else {
            changes[change] = nil
            if hasFailed {
                show(followed.failure, job.summary?.frequentErrors.first?.error ?? Self.unknownError)
            }
        }
    }

    /// Keep Both can have given the item another name than the one asked for, so the job is asked. Without its answer
    /// nothing is selected: the item with that name could be another one.
    private func succeeded(_ change: UUID, _ job: JobID) async {
        guard let items = try? await transfers?.allItems(of: job) else {
            changes[change] = nil
            return
        }
        if let name = items.first.flatMap({ $0.resultPath ?? $0.destination?.path })?.components.last {
            changes[change]?.name = name
        }
        changes[change]?.isDone = true
        dealWithRows()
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
            if case .rename(let old) = change.kind {
                // The view drops the old name from the selection when its row goes.
                guard tab.selection.names.isSubset(of: [old]), !tab.isAtParentRow else { continue }
                tab.selection.select(change.name)
            } else {
                tab.selection.select(change.name)
                // An editor in a pane that is not active would take the keys from the other one.
                if change.kind == .newFolder, let window, window.pane(window.activePane).currentTab === tab {
                    openRename(in: tab)
                }
            }
        }
    }
}

/// By the device numbers, because a folder can be reached through a symbolic link. An item that is a link counts itself.
/// False also when one of them cannot be read.
private func areOnOneVolume(_ items: [VFSPath], _ folder: VFSPath) async -> Bool {
    await withCheckedContinuation { continuation in
        // A volume that does not answer must not block a thread of the concurrency pool.
        DispatchQueue.global(qos: .userInitiated).async {
            let device = deviceNumber(folder, followsLink: true)
            continuation.resume(
                returning: device != nil && items.allSatisfy { deviceNumber($0, followsLink: false) == device })
        }
    }
}

private func deviceNumber(_ path: VFSPath, followsLink: Bool) -> dev_t? {
    let bytes = path.components.reduce(into: Data()) { $0 += Data("/".utf8) + $1.raw }
    // An empty path is the root.
    let name = (bytes.isEmpty ? Data("/".utf8) : bytes).map { CChar(bitPattern: $0) } + [0]
    var status = stat()
    return fstatat(AT_FDCWD, name, &status, followsLink ? 0 : AT_SYMLINK_NOFOLLOW) == 0 ? status.st_dev : nil
}
