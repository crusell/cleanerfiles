/// When the folder of a pane is read again (local-files.md section 4): one refresh at a time, with a pause after each,
/// and one for all the requests that come meanwhile. Made anew for each folder that the pane shows.
@MainActor
final class FolderRefresh {
    private static let shortestPause = Duration.milliseconds(250)

    /// When the last read of the folder ended, whoever asked for it.
    private(set) var lastEnd: Duration?

    private let listing: ListingModel
    private let now: () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private var isRequested = false
    private var isReading = false
    /// Of the refresh that runs. nil for a first listing, which no pause follows.
    private var start: Duration?
    private var earliest = Duration.zero
    private var pause: Task<Void, Never>?

    init(
        _ listing: ListingModel, now: @escaping () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.listing = listing
        self.now = now
        self.sleep = sleep
        // A tab can come back in the middle of a read.
        isReading = listing.isReading
        start = listing.isRefreshing ? now() : nil
    }

    deinit {
        pause?.cancel()
    }

    func request() {
        isRequested = true
        refreshIfDue()
    }

    /// To be called with every update of the listing, in order.
    func follow(_ update: ListingUpdate) {
        if update.isReading {
            isReading = true
            if update.isRefreshing, start == nil { start = now() }  // not requested here
        } else if isReading, !listing.isReading {
            isReading = false
            let end = now()
            lastEnd = end
            if let start {
                earliest = max(earliest, end + max(Self.shortestPause, (end - start) * 2))
            }
            start = nil
            refreshIfDue()
        }
    }

    private func refreshIfDue() {
        // During a read the model would keep the request and start again without a pause.
        guard isRequested, !listing.isReading, pause == nil else { return }
        let time = now()
        guard time >= earliest else {
            pause = Task { [weak self, sleep, earliest] in
                try? await sleep(earliest - time)
                guard !Task.isCancelled, let self else { return }
                pause = nil
                refreshIfDue()
            }
            return
        }
        isRequested = false
        listing.refresh()
        if listing.isReading {
            isReading = true
            start = time
        }
    }
}

extension ListingModel {
    fileprivate var isReading: Bool { state.isReading || isRefreshing }
}

extension ListingUpdate {
    fileprivate var isReading: Bool { state.isReading || isRefreshing }
}

extension ListingState {
    fileprivate var isReading: Bool {
        switch self {
        case .loading, .partial: true
        case .idle, .loaded, .error, .disconnected: false
        }
    }
}
