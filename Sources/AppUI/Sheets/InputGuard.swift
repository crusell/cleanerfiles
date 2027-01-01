import Observation

/// Keeps the buttons of a trust sheet inactive for a moment (security.md section 6.2), so that a Return typed while the
/// sheet appears answers nothing.
@MainActor @Observable final class InputGuard {
    static let delay = Duration.milliseconds(750)
    private(set) var isOpen = false
    private let clock: any Clock<Duration>
    @ObservationIgnored private var wait: Task<Void, Never>?

    init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    /// The sheet, or its next step, has just appeared: closed again, and open after `delay`.
    func start() {
        wait?.cancel()
        isOpen = false
        wait = Task { [weak self, clock] in
            guard (try? await clock.sleep(for: Self.delay)) != nil, !Task.isCancelled else { return }
            self?.isOpen = true
        }
    }
}
