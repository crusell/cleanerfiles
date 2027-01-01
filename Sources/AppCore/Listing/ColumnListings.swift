import VFS

/// Lists the columns of a pane that are not the folder of its tab, each on its own, and keeps the local ones fresh.
/// `PaneFolder` does that for the folder of the tab.
@MainActor
final class ColumnListings {
    /// Folders that an arrow key passes faster than this are not read.
    private static let pause = Duration.milliseconds(100)

    private let services: FolderServices
    private let remote: RemoteConnections?
    private let now: () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    /// The folder of a column is read again.
    private let onRefresh: (Location) -> Void
    private struct Followed {
        let column: FolderColumn
        let refresh: FolderRefresh
        let tasks: [Task<Void, Never>]
    }
    private var followed: [Followed] = []

    init(
        services: FolderServices, remote: RemoteConnections?, now: @escaping () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void, onRefresh: @escaping (Location) -> Void
    ) {
        self.services = services
        self.remote = remote
        self.now = now
        self.sleep = sleep
        self.onRefresh = onRefresh
    }

    deinit {
        for task in followed.flatMap(\.tasks) { task.cancel() }
    }

    /// Follows these columns and no others.
    func follow(_ columns: [FolderColumn]) {
        for old in followed where !columns.contains(where: { $0 === old.column }) {
            for task in old.tasks { task.cancel() }
        }
        followed = columns.map { column in
            followed.first { $0.column === column } ?? start(column)
        }
    }

    /// Reads those of the columns again that show one of these folders.
    func refresh(in directories: Set<Location>) {
        for followed in followed
        where directories.contains(followed.column.location)
            && followed.column.location.fileSystem.isReachable(through: remote)
        { followed.refresh.request() }
    }

    /// The server of these columns is connected now. Reads what waited for that; the rest has been started again by the
    /// connection.
    func connected() {
        for followed in followed {
            let (location, listing) = (followed.column.location, followed.column.listing)
            guard location.fileSystem.isReachable(through: remote) else { continue }
            if listing.state == .idle, let fileSystem = services.fileSystem(location.fileSystem) {
                listing.list(location.path, on: fileSystem)
            } else if case .error = listing.state {
                followed.refresh.request()
            }
        }
    }

    private func start(_ column: FolderColumn) -> Followed {
        let refresh = FolderRefresh(column.listing, now: now, sleep: sleep)
        guard let fileSystem = services.fileSystem(column.location.fileSystem) else {
            return Followed(column: column, refresh: refresh, tasks: [])
        }
        let following = Task { [updates = column.listing.changes, onRefresh, location = column.location] in
            var wasLoaded = false
            for await update in updates {
                refresh.follow(update)
                if update.isRefreshing || wasLoaded && update.state == .loading { onRefresh(location) }
                if update.state == .loaded { wasLoaded = true }
            }
        }
        let watching = Task { [services, remote, sleep, location = column.location, weak column] in
            if column?.listing.state == .idle {
                try? await sleep(Self.pause)
                guard !Task.isCancelled else { return }
            }
            var isReplaced: Bool
            repeat {
                isReplaced = false
                // The watcher comes first, so that no change falls between it and the listing.
                let watch = location.fileSystem == .local ? try? await services.watch(location.path) : nil
                guard !Task.isCancelled, let column, column.isShown else { return }
                // `connected` reads it otherwise.
                guard location.fileSystem.isReachable(through: remote) else { return }
                if column.listing.state == .idle {
                    column.listing.list(location.path, on: fileSystem)
                } else if location.fileSystem == .local {
                    refresh.request()
                }
                // Of a volume that has to be asked again and again, only the folder of the tab is watched.
                guard let watch, !watch.polls else { return }
                for await change in watch.changes {
                    // The last change of a watcher. Another folder can be at the path now; if there is none, the listing
                    // says so until the row in the column before goes.
                    isReplaced = change == .rootChanged
                    if !isReplaced { refresh.request() }
                }
            } while isReplaced && !Task.isCancelled
        }
        return Followed(column: column, refresh: refresh, tasks: [following, watching])
    }
}
