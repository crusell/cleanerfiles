import VFS

/// Opens what a drag hovers over, and takes the tabs back when the drag has ended (ui.md section 4.5). One per window.
///
/// It never receives promised files: macOS allows that only while a drop is performed (ui.md section 4.3).
@MainActor package final class SpringLoading {
    /// The default of the setting.
    package static let delay = Duration.milliseconds(600)

    /// A tab that spring-loading has navigated.
    private struct Trip {
        weak var tab: TabModel?
        let start: TabPlace
        /// Of the folder where spring-loading put the tab. Another one means that somebody else has moved it since.
        let visit: Int

        @MainActor var isAway: Bool { tab?.visit == visit }
    }

    private let clock: any Clock<Duration>
    private let settings: SettingsModel
    private var target: AnyHashable?
    private var waiting: Task<Void, Never>?
    private var trips: [Trip] = []

    package init(clock: any Clock<Duration> = ContinuousClock(), settings: SettingsModel = SettingsModel()) {
        self.settings = settings
        self.clock = clock
    }

    /// The target under the drag. The same id goes on waiting, another one starts anew, nil stops.
    package func hover(_ id: AnyHashable?, open: @escaping @MainActor () -> Void) {
        guard id != target else { return }
        target = id
        waiting?.cancel()
        waiting = nil
        guard id != nil, let delay = settings.springLoadingDelay else { return }
        waiting = Task { [weak self, clock] in
            try? await clock.sleep(for: .milliseconds(delay))
            // Also cancelled when the drag ended after the time had come, but before this went on.
            guard !Task.isCancelled, self != nil else { return }
            open()
        }
    }

    /// Navigates the tab and remembers where it was before the first time in this drag. Does nothing when the tab shows
    /// the folder already.
    package func navigate(_ tab: TabModel, to location: Location) {
        guard tab.location != location || tab.showsResults else { return }
        // The user may have moved the tab since, and then it returns to where the user went.
        let start = trips.first { $0.tab === tab && $0.isAway }?.start ?? tab.place
        trips.removeAll { $0.tab == nil || $0.tab === tab }
        tab.navigate(to: location)
        trips.append(Trip(tab: tab, start: start, visit: tab.visit))
    }

    /// Whether a tab is away.
    package var isAway: Bool { trips.contains(where: \.isAway) }

    /// The drag has ended, by drop or cancel: stops waiting and takes every navigated tab back. Can be called more than
    /// once.
    package func end() {
        hover(nil) {}
        let ended = trips
        trips = []
        for trip in ended where trip.isAway { trip.tab?.goBack(to: trip.start) }
    }
}
