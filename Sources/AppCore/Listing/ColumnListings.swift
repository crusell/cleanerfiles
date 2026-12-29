import VFS

/// Lists the columns of a pane that are not the folder of its tab, each on its own, and keeps the local ones fresh.
/// `PaneFolder` does that for the folder of the tab.
@MainActor
final class ColumnListings {
    /// Folders that an arrow key passes faster than this are not read.
    private static let pause = Duration.milliseconds(100)

    private let services: FolderServices
    private let now: () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var followed: [(column: FolderColumn, tasks: [Task<Void, Never>])] = []

    init(
        services: FolderServices, now: @escaping () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.services = services
        self.now = now
        self.sleep = sleep
    }

    deinit {
        for task in followed.flatMap(\.tasks) { task.cancel() }
    }

    /// Follows these columns and no others.
    func follow(_ columns: [FolderColumn]) {
        for (column, tasks) in followed where !columns.contains(where: { $0 === column }) {
            for task in tasks { task.cancel() }
        }
        followed = columns.map { column in
            followed.first { $0.column === column } ?? (column, start(column))
        }
    }

    private func start(_ column: FolderColumn) -> [Task<Void, Never>] {
        guard let fileSystem = services.fileSystem(column.location.fileSystem) else { return [] }
        let refresh = FolderRefresh(column.listing, now: now, sleep: sleep)
        let following = Task { [updates = column.listing.changes] in
            for await update in updates { refresh.follow(update) }
        }
        let watching = Task { [services, sleep, location = column.location, weak column] in
            if column?.listing.state == .idle {
                try? await sleep(Self.pause)
                guard !Task.isCancelled else { return }
            }
            // The watcher comes first, so that no change falls between it and the listing.
            let watch = location.fileSystem == .local ? try? await services.watch(location.path) : nil
            guard !Task.isCancelled, let listing = column?.isShown == true ? column?.listing : nil else { return }
            if listing.state == .idle {
                listing.list(location.path, on: fileSystem)
            } else if watch != nil {
                refresh.request()
            }
            // Of a volume that has to be asked again and again, only the folder of the tab is watched.
            guard let watch, !watch.polls else { return }
            // The column of a folder that is gone goes with its row in the column before.
            for await change in watch.changes where change != .rootChanged { refresh.request() }
        }
        return [following, watching]
    }
}
