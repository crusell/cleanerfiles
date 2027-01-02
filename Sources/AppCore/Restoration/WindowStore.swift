import Foundation

/// Keeps the snapshot of each open main window under `window.<WindowID>`, at most a second behind the window.
@MainActor
final class WindowStore {
    private static let delay = Duration.seconds(1)
    private static let prefix = "window."
    /// The windows in the order in which they were last used, the latest at the end.
    private static let orderKey = "windowOrder"

    private struct Weak {
        weak var window: WindowModel?
    }

    private let defaults: UserDefaults
    private let sleep: @Sendable (Duration) async throws -> Void
    private var open: [WindowID: Weak] = [:]
    /// The windows that close after this do so because the app quits.
    private var isQuitting = false

    init(_ defaults: UserDefaults, clock: some Clock<Duration> = ContinuousClock()) {
        self.defaults = defaults
        sleep = { try await clock.sleep(for: $0) }
    }

    /// The windows that can be opened again, the one to be in front at the end. What is stored of any other is removed.
    func storedWindows() -> [WindowID] {
        var windows: [WindowID] = []
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) {
            guard let id = WindowID(uuidString: String(key.dropFirst(Self.prefix.count))) else { continue }
            if snapshot(of: id) == nil { defaults.removeObject(forKey: key) } else { windows.append(id) }
        }
        let order = order
        return windows.sorted { order.firstIndex(of: $0) ?? -1 < order.firstIndex(of: $1) ?? -1 }
    }

    /// The user does not want the windows of the last session.
    func removeAll() {
        for id in storedWindows() { defaults.removeObject(forKey: Self.key(id)) }
        order = []
    }

    func snapshot(of id: WindowID) -> WindowSnapshot? {
        defaults.data(forKey: Self.key(id)).flatMap(WindowSnapshot.init)
    }

    func opened(_ window: WindowModel) {
        open[window.id] = Weak(window: window)
        follow(window)
    }

    func closed(_ id: WindowID) {
        guard !isQuitting else { return }
        open[id] = nil
        order.removeAll { $0 == id }
        defaults.removeObject(forKey: Self.key(id))
    }

    func becameKey(_ id: WindowID) {
        // While the app quits, the windows behind become key as those in front close.
        guard !isQuitting, order.last != id else { return }
        order = order.filter { $0 != id } + [id]
    }

    private var order: [WindowID] {
        get { (defaults.stringArray(forKey: Self.orderKey) ?? []).compactMap(WindowID.init) }
        set { defaults.set(newValue.map(\.uuidString), forKey: Self.orderKey) }
    }

    func appWillQuit() {
        isQuitting = true
        for window in open.values.compactMap(\.window) { write(window) }
    }

    /// Writes the window as it is now, and again after its next change.
    private func follow(_ window: WindowModel) {
        track(for: self) {
            write(window)
        } onChange: { [weak window] store in
            Task { [weak store, sleep = store.sleep] in
                try? await sleep(Self.delay)
                guard let store, let window, !store.isQuitting, store.open[window.id]?.window === window else { return }
                store.follow(window)
            }
        }
    }

    private func write(_ window: WindowModel) {
        // Encoding fails only for a number that is not finite. The last snapshot then stays.
        if let data = try? JSONEncoder().encode(WindowSnapshot(window)) {
            defaults.set(data, forKey: Self.key(window.id))
        }
    }

    private static func key(_ id: WindowID) -> String { prefix + id.uuidString }
}
