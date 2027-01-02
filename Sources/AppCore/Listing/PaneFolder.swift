import Foundation
import LocalFS
import Observation
import VFS

/// The folder that a pane shows: lists it, keeps it fresh and says what the pane shows (ui.md section 2.2,
/// local-files.md section 4).
///
/// It follows the window from `init` on. No task holds it, and its end stops the watcher and everything else.
@MainActor @Observable
public final class PaneFolder {
    private static let oldListing = Duration.seconds(5)
    private static let longInactivity = Duration.seconds(30)
    private static let freeSpaceInterval = Duration.seconds(10)

    public let window: WindowModel
    public let side: PaneSide
    public var pane: PaneModel { window.pane(side) }
    public var tab: TabModel { pane.currentTab }
    /// As the listing says, and Connecting while an SMB share is being mounted for the tab.
    public var summary: PaneSummary {
        var summary = listedSummary
        if tab.shareMount != nil { summary.state = .connecting }
        return summary
    }
    private var listedSummary = PaneSummary()
    public var volumeNames: [VFSPath: String] { volumes.mapValues(\.name) }
    private var volumes: [VFSPath: MountedVolume] = [:]
    /// The name of the volume that the local folder is on.
    public var volumeName: String? {
        guard tab.location.fileSystem == .local else { return nil }
        return tab.location.path.mountPoint(in: volumes.keys).flatMap { volumes[$0]?.name }
    }
    /// Set by whoever sees the activation of the app. AppCore does not import AppKit.
    public var isAppActive = true {
        didSet {
            if isAppActive != oldValue { appActivityChanged() }
        }
    }
    /// nil: no watcher.
    package private(set) var watchedFolder: VFSPath?

    /// One visit of a tab to a folder. Every navigation makes another, also one to the same location, and so does every
    /// change between the folder and the results of a search.
    private struct Visit {
        let tab: TabModel
        let number: Int  // `TabModel.visit`
        let location: Location
        /// What the rows are the results of; nil when they are those of the folder.
        let search: SearchRequest.Subject?
        let refresh: FolderRefresh
        /// Whether it is among the recent folders. Later listings of it are refreshes.
        var isRecorded = false
    }

    /// Why the pane went to this place of a tab on its own. The next navigation ends it.
    private struct Notice {
        weak var tab: TabModel?
        let visit: Int
        let note: PaneNote
    }

    /// nil where nothing connects. A folder on a server is then listed at once.
    @ObservationIgnored let remote: RemoteConnections?
    @ObservationIgnored private let services: FolderServices
    @ObservationIgnored private let now: () -> Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    @ObservationIgnored private let columnListings: ColumnListings

    @ObservationIgnored private var visit: Visit?
    @ObservationIgnored private var isVisible = false
    /// nil while the pane is the active one.
    @ObservationIgnored private var inactiveSince: Duration?
    @ObservationIgnored private var notice: Notice?
    @ObservationIgnored private var watchPolls = false
    /// The folder is on a server and shows, and is to be read once that is connected.
    @ObservationIgnored private var awaitsConnection = false

    @ObservationIgnored private var selectionTrackings = 0
    @ObservationIgnored private var needsMeasuring = false
    /// Raised when the numbers of the selection are cleared, so that a result from before that is recognised.
    @ObservationIgnored private var clearings = 0
    /// When a folder was last asked for its free space, and the answer. Older ones are removed.
    @ObservationIgnored private var freeSpace: [Location: (time: Duration, bytes: UInt64?)] = [:]

    @ObservationIgnored private var followingVolumes: Task<Void, Never>?
    @ObservationIgnored private var followingListing: Task<Void, Never>?
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var measuring: Task<Void, Never>?
    @ObservationIgnored private var askingCapabilities: Task<Void, Never>?
    /// Of the last question for the capabilities: the answer of an older one is too old to keep.
    @ObservationIgnored private var capabilityQuestion = 0
    @ObservationIgnored private var askingFreeSpace: Task<Void, Never>?

    public init(
        window: WindowModel, side: PaneSide, services: FolderServices = .system, remote: RemoteConnections? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) {
        self.window = window
        self.side = side
        self.services = services
        self.remote = remote
        let start = clock.now
        let now = { start.duration(to: clock.now) }
        let sleep: @Sendable (Duration) async throws -> Void = { try await clock.sleep(for: $0) }
        self.now = now
        self.sleep = sleep
        columnListings = ColumnListings(services: services, remote: remote, now: now, sleep: sleep) { [weak window] in
            window?.folderSizes?.drop(around: $0)
        }

        follow(since: .zero)
        followColumns()
        if remote != nil { followConnection() }
        followingVolumes = Task { [weak self, volumes = services.volumes()] in
            for await mounted in volumes {
                self?.volumesChanged(to: mounted)
            }
        }
    }

    deinit {
        followingVolumes?.cancel()
        followingListing?.cancel()
        watching?.cancel()
        measuring?.cancel()
        askingCapabilities?.cancel()
        askingFreeSpace?.cancel()
    }

    public func windowBecameKey() {
        guard isVisible, let visit, isCurrent(visit), visit.search == nil, visit.location.fileSystem == .local,
            let lastEnd = visit.refresh.lastEnd, now() - lastEnd > Self.oldListing
        else { return }
        visit.refresh.request()
    }

    /// A job has changed these folders. A pane that is hidden reads its folder again when it is shown.
    func directoriesChanged(_ directories: Set<Location>) {
        if isVisible, let visit, isCurrent(visit), visit.search == nil, directories.contains(visit.location),
            isReachable(visit)
        {
            visit.refresh.request()
        }
        columnListings.refresh(in: directories)
    }

    /// The folder that the user typed for the current tab. Does not look whether it exists.
    public func path(typed text: String) async throws -> VFSPath {
        let location = tab.location
        // The text can say less than the bytes of the names do.
        if text == location.path.typed { return location.path }
        guard let typed = TypedPath(text) else { throw VFSError.nameInvalid(text) }
        guard let fileSystem = services.fileSystem(location.fileSystem) else {
            throw VFSError.unsupported(operation: "makeName")
        }
        // The engine would connect again for it.
        guard location.fileSystem.isReachable(through: remote) else { throw VFSError.connectionLost }
        var path: VFSPath
        switch typed.start {
        case .root: path = .root
        case .folder: path = location.path
        case .home:
            guard location.fileSystem == .local else { throw VFSError.nameInvalid("~") }
            path = services.homeFolder
        }
        for _ in 0..<typed.ascents {
            path = path.parent ?? .root
        }
        for name in typed.names {
            path = try path.appending(await fileSystem.makeName(name))
        }
        return path
    }

    // MARK: - Following the window

    /// Brings everything in line with the window, which has changed at `time`.
    private func follow(since time: Duration) {
        track(for: self) {
            _ = (window.visiblePanes, window.activePane, tab.visit)
        } onChange: { folder in
            let time = folder.now()
            Task { [weak folder] in folder?.follow(since: time) }
        }

        let isActive = window.activePane == side
        let wasInactiveLong = isActive && inactiveSince.map { time - $0 >= Self.longInactivity } ?? false
        inactiveSince = isActive ? nil : inactiveSince ?? time

        let wasVisible = isVisible
        isVisible = window.visiblePanes.contains(side)
        let isNewVisit = visit.map { !isCurrent($0) } ?? true
        if isNewVisit { beginVisit() }
        if !isVisible {
            stopWatching()
        } else if isNewVisit || !wasVisible {
            show()
        } else if wasInactiveLong, let visit, visit.search == nil, isReachable(visit) {
            visit.refresh.request()
        }
    }

    private func followColumns() {
        track(for: self) {
            _ = (window.visiblePanes, tab.location, tab.folderColumns)
        } onChange: { folder in
            Task { [weak folder] in folder?.followColumns() }
        }
        let isVisible = window.visiblePanes.contains(side)
        let columns = isVisible ? tab.folderColumns.filter { !$0.isActive } : []
        columnListings.follow(columns)
    }

    private func followConnection() {
        track(for: self) {
            _ = (connectionState, remote?.states.isWaitingForService)
        } onChange: { folder in
            Task { [weak folder] in folder?.followConnection() }
        }
        guard let visit, isCurrent(visit), visit.location.fileSystem != .local else { return }
        var summary = listedSummary
        summary.state = state(of: ListingUpdate(visit.tab.listing))
        assign(summary)
        guard isVisible else { return }
        if !isReachable(visit) {
            awaitsConnection = true
        } else if awaitsConnection {
            awaitsConnection = false
            // What the end of the connection interrupted has been started again by `EngineEventRouter`.
            switch visit.tab.listing.state {
            case .idle: list(visit)
            case .error: visit.refresh.request()
            case .loading, .partial, .loaded, .disconnected: break
            }
            // Perhaps another mode of the same connection now, such as legacy SCP after a change of its protocol.
            askCapabilities(of: visit, again: true)
            columnListings.connected()
        }
    }

    private func isReachable(_ visit: Visit) -> Bool { visit.location.fileSystem.isReachable(through: remote) }

    /// Whether the pane still shows this visit. Also right after a navigation that `follow` has not dealt with yet.
    private func isCurrent(_ visit: Visit) -> Bool {
        visit.tab === tab && visit.number == tab.visit
    }

    private func beginVisit() {
        stopWatching()
        let tab = tab
        let location = tab.location
        let listing = tab.listing
        let visit = Visit(
            tab: tab, number: tab.visit, location: location, search: tab.requestedResults,
            refresh: FolderRefresh(listing, now: now, sleep: sleep))
        self.visit = visit

        let updates = listing.changes
        let update = ListingUpdate(listing)
        let note = notice.flatMap { $0.tab === tab && $0.visit == tab.visit ? $0.note : nil }
        clearings += 1
        assign(
            PaneSummary(
                // Whether an old denial is one of privacy is not known here, and `show` lists the folder again.
                state: isLocalDenial(update, at: location) ? .loading : state(of: update),
                itemCount: update.rows.order.count, freeSpace: freeSpace[location]?.bytes, note: note,
                isSearch: visit.search != nil))
        trackSelection()
        measureSelection()

        followingListing?.cancel()
        followingListing = Task { [weak self, services] in
            for await update in updates {
                // The task may have been resumed with this update before it was cancelled.
                guard !Task.isCancelled else { return }
                visit.refresh.follow(update)
                var isPrivacyDenial = false
                if isLocalDenial(update, at: location) {
                    isPrivacyDenial = await services.isPrivacyDenial(location.path)
                    guard !Task.isCancelled else { return }
                }
                self?.apply(update, isPrivacyDenial: isPrivacyDenial)
            }
        }
    }

    // MARK: - Showing and watching

    /// The watcher comes first, so that no change falls between it and the listing.
    private func show() {
        guard let visit else { return }
        stopWatching()
        awaitsConnection = false
        let location = visit.location
        watching = Task { [weak self, services] in
            if visit.tab.isUnchecked, location.fileSystem == .local {
                let whereabouts = await services.whereabouts(of: location, bookmark: visit.tab.bookmark)
                let nearest =
                    whereabouts == .unchanged
                    ? location.path : await services.nearestFolder(to: location, whereabouts)
                guard !Task.isCancelled, self?.checked(visit, whereabouts, nearest: nearest) == true else { return }
            }
            // Without a watcher the listing says what is wrong with the folder. Results come from many folders and have none.
            var watch =
                location.fileSystem == .local && visit.search == nil ? try? await services.watch(location.path) : nil
            guard !Task.isCancelled, let isWatched = self?.start(visit, watch) else { return }
            if !isWatched { watch = nil }
            guard let watch else { return }
            for await change in watch.changes {
                guard change == .rootChanged else {
                    visit.refresh.request()
                    continue
                }
                let whereabouts = await watch.locate()
                let nearest = await services.nearestFolder(to: location, whereabouts)
                guard !Task.isCancelled else { return }
                self?.rootChanged(visit, whereabouts, nearest: nearest)
                return
            }
        }
    }

    /// Lists the folder, or searches. False when it is not to be watched.
    private func start(_ visit: Visit, _ watch: FolderWatch?) -> Bool {
        guard isCurrent(visit), window.visiblePanes.contains(side) else { return false }
        let isWatched = watch.map { isAppActive || !$0.polls } ?? false
        watchedFolder = isWatched ? visit.location.path : nil
        watchPolls = watch?.polls ?? false

        connectIfFirstShown(visit.tab)
        guard isReachable(visit) else {
            awaitsConnection = true
            return isWatched
        }
        if let search = visit.search {
            // A search runs again only when the user asks for it.
            if visit.tab.listing.state == .idle { list(resultsOf: search, in: visit) }
        } else if visit.tab.listing.state == .idle {
            list(visit)
        } else {
            visit.refresh.request()
        }
        askCapabilities(of: visit)
        return isWatched
    }

    private func list(_ visit: Visit) {
        guard let fileSystem = services.fileSystem(visit.location.fileSystem) else { return }
        visit.tab.listing.list(visit.location.path, on: fileSystem)
    }

    /// `again` asks also when the tab has capabilities, and keeps them until the answer comes, so that nothing blinks.
    private func askCapabilities(of visit: Visit, again: Bool = false) {
        guard again || visit.tab.capabilities == nil, let fileSystem = services.fileSystem(visit.location.fileSystem)
        else { return }
        askingCapabilities?.cancel()
        capabilityQuestion += 1
        let question = capabilityQuestion
        askingCapabilities = Task {
            [weak self, weak tab = visit.tab, number = visit.number, location = visit.location] in
            let capabilities = try? await fileSystem.capabilities(at: location.path)
            guard let self, question == self.capabilityQuestion, let tab, tab.visit == number, let capabilities
            else { return }
            tab.capabilities = capabilities
        }
    }

    /// The listing keeps this and runs it again when it is reloaded, also when another pane shows the tab by then.
    private func list(resultsOf subject: SearchRequest.Subject, in visit: Visit) {
        let notes = SearchNotes(for: visit.tab, visit: visit.number)
        visit.tab.listing.list(from: { [weak tab = visit.tab, services] in
            let request = SearchRequest(
                subject, includesHidden: tab?.listing.arrangement.showsHiddenFiles ?? false)
            return results(of: services.search(request), onNote: notes.beginRun())
        })
    }

    private func stopWatching() {
        watching?.cancel()
        watching = nil
        watchedFolder = nil
    }

    private func appActivityChanged() {
        guard isVisible, let visit, isCurrent(visit), visit.location.fileSystem == .local else { return }
        if !isAppActive {
            // A watcher that is still starting is looked at when it has.
            if watchedFolder != nil, watchPolls { stopWatching() }
        } else if watchedFolder == nil {
            show()
        }
    }

    // MARK: - A folder that is gone

    /// The folder of a restored tab. Returns whether it is still where it was; the tab goes elsewhere if it is not.
    private func checked(
        _ visit: Visit, _ whereabouts: FolderBookmark.Whereabouts, nearest: VFSPath
    ) -> Bool {
        guard isCurrent(visit) else { return false }
        guard nearest != visit.location.path else {
            visit.tab.isUnchecked = false
            return true
        }
        if case .moved = whereabouts {
            visit.tab.folderMoved(to: nearest)
        } else {
            rootChanged(visit, whereabouts, nearest: nearest)
        }
        return false
    }

    private func rootChanged(_ visit: Visit, _ whereabouts: FolderBookmark.Whereabouts, nearest: VFSPath) {
        guard isCurrent(visit) else { return }
        let left = visit.location.path
        if case .moved = whereabouts {
            leave(for: nearest, nil)
        } else if nearest == left {
            show()
        } else if nearest.typed.caseInsensitiveCompare("/Volumes") == .orderedSame {
            // Nobody wants to see the list of volumes in place of one that is not mounted.
            leave(for: services.homeFolder, .volumeGone(name: left.components[1].display))
        } else {
            leave(for: nearest, .folderGone(name: left.components.last?.display ?? ""))
        }
    }

    private func volumesChanged(to mounted: [VFSPath: MountedVolume]) {
        let before = volumes
        volumes = mounted
        // The root volume cannot go, so a list without it is wrong.
        let vanished = before.filter { mounted[$0.key] == nil && $0.key != .root }
        let location = tab.location
        guard location.fileSystem == .local else { return }
        guard let mountPoint = location.path.mountPoint(in: vanished.keys), let volume = vanished[mountPoint] else {
            return
        }
        stopWatching()
        // A volume that is renamed gets another mount point. A second volume with the same UUID was there before.
        let renamed = mounted.first { volume.uuid != nil && $0.value.uuid == volume.uuid && before[$0.key] == nil }
        let inVolume = location.path.components.dropFirst(mountPoint.components.count)
        if let renamed, let path = try? VFSPath(components: renamed.key.components + inVolume) {
            leave(for: path, nil)
        } else {
            leave(for: services.homeFolder, .volumeGone(name: volume.name))
        }
    }

    /// Why the tab shows another folder than was asked for, until it goes elsewhere.
    func note(_ note: PaneNote) { notice = Notice(tab: tab, visit: tab.visit, note: note) }

    private func leave(for path: VFSPath, _ reason: PaneNote?) {
        tab.navigate(to: Location(fileSystem: .local, path: path))
        notice = reason.map { Notice(tab: tab, visit: tab.visit, note: $0) }
    }

    // MARK: - The summary

    private func apply(_ update: ListingUpdate, isPrivacyDenial: Bool) {
        if let visit, isCurrent(visit) {
            visit.tab.listingChanged()
            window.fileCommands.listingChanged(in: visit.tab)
            // The second is a listing from the start, as after a reconnect.
            if update.isRefreshing || visit.isRecorded && update.state == .loading {
                window.folderSizes?.drop(around: visit.location)
            }
            window.inspector?.listingChanged(in: visit.tab)
        }
        var summary = listedSummary
        summary.state = state(of: update, isPrivacyDenial: isPrivacyDenial)
        summary.itemCount = update.rows.order.count
        assign(summary)
        if update.change != .stateChanged { measureSelection() }
        if update.state == .loaded, !update.isRefreshing {
            readFreeSpace()
            if let visit, !visit.isRecorded, visit.search == nil, isCurrent(visit) {
                self.visit?.isRecorded = true
                window.recentFolders.add(visit.location)
                makeBookmark(visit)
            }
        }
    }

    /// For the next start of the app. Only of a folder that has been listed, so that macOS does not ask about others.
    private func makeBookmark(_ visit: Visit) {
        guard visit.location.fileSystem == .local else { return }
        Task { [services, weak tab = visit.tab] in
            let found = await services.findFolder(visit.location.path, tab?.bookmark)
            if let tab, tab.visit == visit.number { tab.bookmark = found?.bookmark }
        }
    }

    private func assign(_ summary: PaneSummary) {
        if summary != listedSummary { listedSummary = summary }
    }

    private func state(of update: ListingUpdate, isPrivacyDenial: Bool = false) -> PaneState {
        var condition = PaneCondition(listing: update.state, fileSystem: tab.location.fileSystem)
        condition.isRefreshing = update.isRefreshing
        condition.entryCount = update.rows.entries.count
        condition.visibleCount = update.rows.order.count
        condition.hasFilter = tab.filter?.isEmpty == false
        condition.isSearch = visit?.search != nil
        condition.isPrivacyDenial = isPrivacyDenial
        if let remote, tab.location.fileSystem != .local {
            condition.connection = connectionState
            condition.isWaitingForService = remote.states.isWaitingForService
        }
        return condition.paneState
    }

    private func trackSelection() {
        selectionTrackings += 1
        track(for: self) {
            _ = tab.selection
        } onChange: { [selectionTrackings] folder in
            Task { [weak folder] in
                // Of an earlier visit, which may have been to the same tab.
                guard let folder, folder.selectionTrackings == selectionTrackings else { return }
                folder.trackSelection()
                folder.measureSelection()
            }
        }
    }

    /// One measurement at a time. While it runs, only the latest request waits.
    private func measureSelection() {
        guard let visit, isCurrent(visit) else { return }
        let names = visit.tab.selection.names
        guard !names.isEmpty else {
            clearings += 1
            needsMeasuring = false
            var summary = listedSummary
            summary.selectedCount = 0
            summary.selectedSize = nil
            assign(summary)
            return
        }
        guard measuring == nil else {
            needsMeasuring = true
            return
        }
        needsMeasuring = false
        measuring = Task { [weak self, rows = visit.tab.listing.rows, clearings] in
            let (count, size) = await measured(names, in: rows)
            self?.selectionMeasured(count, size, for: visit, clearings)
        }
    }

    private func selectionMeasured(_ count: Int, _ size: UInt64?, for visit: Visit, _ clearings: Int) {
        measuring = nil
        if clearings == self.clearings, isCurrent(visit) {
            var summary = listedSummary
            summary.selectedCount = count
            summary.selectedSize = size
            assign(summary)
        }
        if needsMeasuring { measureSelection() }
    }

    private func readFreeSpace() {
        // The engine would connect again for it.
        guard let visit, isCurrent(visit), isReachable(visit),
            let fileSystem = services.fileSystem(visit.location.fileSystem)
        else { return }
        let location = visit.location
        let time = now()
        freeSpace = freeSpace.filter { $0.key == location || time - $0.value.time < Self.freeSpaceInterval }
        let known = freeSpace[location]
        if let known, time - known.time < Self.freeSpaceInterval { return }
        freeSpace[location] = (time, known?.bytes)
        askingFreeSpace = Task { [weak self] in
            let bytes = try? await fileSystem.freeSpace(at: location.path)
            self?.freeSpaceRead(bytes, at: location)
        }
    }

    private func freeSpaceRead(_ bytes: UInt64?, at location: Location) {
        freeSpace[location]?.bytes = bytes
        guard tab.location == location else { return }
        var summary = listedSummary
        summary.freeSpace = bytes
        assign(summary)
    }
}

@concurrent private func measured(_ names: Set<FileName>, in rows: ListingRows) async -> (Int, UInt64?) {
    rows.measure(names)
}

/// Puts the note of a search on its tab, unless the tab is no longer on that visit or the search has run again since.
@MainActor private final class SearchNotes {
    private weak var tab: TabModel?
    private let visit: Int
    private var run = 0

    init(for tab: TabModel, visit: Int) {
        self.tab = tab
        self.visit = visit
    }

    func beginRun() -> @MainActor @Sendable (SearchNote) -> Void {
        run += 1
        set(nil, of: run)
        return { [run] in self.set($0, of: run) }
    }

    private func set(_ note: SearchNote?, of run: Int) {
        guard let tab, tab.visit == visit, run == self.run, tab.search?.note != note else { return }
        tab.search?.note = note
    }
}

/// The items that are found as rows. The end of the reader ends the search.
private func results(
    of events: AsyncStream<SearchEvent>, onNote: @escaping @MainActor @Sendable (SearchNote) -> Void
) -> AsyncThrowingStream<[Entry], any Error> {
    let (rows, continuation) = AsyncThrowingStream.makeStream(of: [Entry].self)
    let reading = Task { @concurrent in
        for await event in events {
            switch event {
            case .found(let items): continuation.yield(items.map { $0.entry.result(at: $0.path) })
            case .note(let note): await onNote(note)
            }
        }
        continuation.finish()
    }
    continuation.onTermination = { _ in reading.cancel() }
    return rows
}

extension TabModel {
    /// What the results that show are of; nil while the folder's own rows show.
    fileprivate var requestedResults: SearchRequest.Subject? {
        guard let search, search.showsResults else { return nil }
        return switch search.subject {
        case .name(let text): .name(text, below: location.path)
        case .tag(let tag): .tag(tag)
        }
    }
}

extension ListingUpdate {
    /// What the listing shows now.
    @MainActor fileprivate init(_ listing: ListingModel) {
        self.init(
            change: .stateChanged, rows: listing.rows, state: listing.state, isRefreshing: listing.isRefreshing)
    }
}

private func isLocalDenial(_ update: ListingUpdate, at location: Location) -> Bool {
    if case .error(.permissionDenied) = update.state { location.fileSystem == .local } else { false }
}

extension FolderServices {
    /// Whether a local folder is still there. Only a folder that is certainly missing is looked for elsewhere; for
    /// anything else the listing says what is wrong.
    fileprivate func whereabouts(of location: Location, bookmark: Data?) async -> FolderBookmark.Whereabouts {
        guard let fileSystem = fileSystem(location.fileSystem) else { return .unchanged }
        do {
            if try await fileSystem.stat(location.path, followSymlinks: true).kind == .directory { return .unchanged }
        } catch VFSError.notFound, VFSError.notADirectory {
        } catch {
            return .unchanged
        }
        let found = await findFolder(location.path, bookmark)
        return found.map { .moved(to: $0.path) } ?? .gone
    }

    /// Where to go after the folder at `location` has been moved, renamed or deleted: its new place, or the first
    /// folder that exists from its own path upwards, as that path is spelled.
    fileprivate func nearestFolder(
        to location: Location, _ whereabouts: FolderBookmark.Whereabouts
    ) async -> VFSPath {
        if case .moved(let path) = whereabouts { return path }
        guard let fileSystem = fileSystem(location.fileSystem) else { return .root }
        var path = location.path
        while let parent = path.parent {
            if let entry = try? await fileSystem.stat(path, followSymlinks: true), entry.kind == .directory {
                return path
            }
            path = parent
        }
        return .root
    }
}

extension VFSPath {
    /// The longest of these that the path is in.
    func mountPoint(in mountPoints: some Sequence<VFSPath>) -> VFSPath? {
        var longest: VFSPath?
        for mountPoint in mountPoints
        where mountPoint.components.count >= longest?.components.count ?? 0
            && components.starts(with: mountPoint.components)
        {
            longest = mountPoint
        }
        return longest
    }
}
