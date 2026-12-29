import Observation
import VFS

/// The folders that panes of any window have shown, newest first. Not stored.
@MainActor @Observable
public final class RecentFolders {
    static let limit = 10

    public private(set) var locations: [Location] = []

    public init() {}

    func add(_ location: Location) {
        guard locations.first != location else { return }
        locations = Array(([location] + locations.filter { $0 != location }).prefix(Self.limit))
    }
}
