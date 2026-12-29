import Foundation
import Observation

/// The text of the toolbar's search field, which belongs to the active tab.
@MainActor @Observable public final class SearchFieldModel {
    private static let pause = Duration.milliseconds(200)

    public private(set) var text = ""

    /// The views that show the text. The customisation sheet of the toolbar makes one of its own.
    @ObservationIgnored package let views = NSHashTable<AnyObject>.weakObjects()

    @ObservationIgnored private let window: WindowModel
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Searches for `text` once the pause is over.
    @ObservationIgnored private var waiting: Task<Void, Never>?
    /// What `text` belongs to: the tab, its visit and what it searched for when the field last looked.
    @ObservationIgnored private weak var tab: TabModel?
    @ObservationIgnored private var visit = 0
    @ObservationIgnored private var searched: String?

    public init(window: WindowModel, clock: some Clock<Duration> = ContinuousClock()) {
        self.window = window
        sleep = { try await clock.sleep(for: $0) }
        follow()
    }

    deinit { waiting?.cancel() }

    /// Whether the field takes text: the state of .find.
    public var state: CommandState { window.state(of: .find) }

    /// Searches after a pause of 200 ms; an empty text ends a search by name at once. The items of a tag stay, because
    /// the field is empty while they show.
    public func type(_ text: String) {
        adopt()
        guard state.isEnabled else { return }
        self.text = text
        waiting?.cancel()
        waiting = nil
        if text.allSatisfy(\.isWhitespace) {
            if tab?.search?.text != nil { tab?.endSearch() }
            remember()
        } else {
            waiting = Task { [weak self, sleep] in
                do { try await sleep(Self.pause) } catch { return }
                // It may have been cancelled after the pause ended.
                if !Task.isCancelled { self?.submit() }
            }
        }
    }

    /// Searches at once.
    public func submit() {
        adopt()
        waiting?.cancel()
        waiting = nil
        // A blank text has ended the search already, and the field of a tag search is empty.
        guard state.isEnabled, !text.allSatisfy(\.isWhitespace) else { return }
        tab?.search(for: text)
        remember()
    }

    /// Esc: ends the search and moves the focus to the file view.
    public func cancel() {
        adopt()
        waiting?.cancel()
        waiting = nil
        text = ""
        tab?.endSearch()
        remember()
        window.onFocusFileView?()
    }

    /// Searches at once if a text waits, and moves the focus to the file view.
    public func moveDown() {
        adopt()
        if waiting != nil { submit() }
        window.onFocusFileView?()
    }

    private var activeTab: TabModel { window.pane(window.activePane).currentTab }

    private func follow() {
        track(for: self) {
            let tab = activeTab
            _ = (tab.visit, tab.search?.text)
        } onChange: { field in
            Task { [weak field] in field?.follow() }
        }
        adopt()
    }

    /// Drops a waiting text and shows that of the active tab, if the field no longer belongs to what is there. Every
    /// method asks, because `follow` hears of a change later.
    private func adopt() {
        let active = activeTab
        guard active !== tab || active.visit != visit || active.search?.text != searched else { return }
        waiting?.cancel()
        waiting = nil
        tab = active
        remember()
        text = searched ?? ""
    }

    /// What the field has done itself is no reason to reset what is being typed.
    private func remember() {
        visit = tab?.visit ?? 0
        searched = tab?.search?.text
    }
}
