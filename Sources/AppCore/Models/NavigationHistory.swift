import VFS

/// What Back and Forward restore.
public struct HistoryEntry: Equatable, Codable, Sendable {
    public var location: Location
    /// The name of the top visible row.
    public var scrollAnchor: FileName?
    public var selection: Selection

    public init(location: Location, scrollAnchor: FileName? = nil, selection: Selection = Selection()) {
        self.location = location
        self.scrollAnchor = scrollAnchor
        self.selection = selection
    }
}

/// The back and forward stacks of one tab.
public struct NavigationHistory: Equatable, Sendable {
    public static let limit = 100

    /// Newest last.
    public private(set) var back: [HistoryEntry] = []
    /// Newest last.
    public private(set) var forward: [HistoryEntry] = []

    public init() {}

    init(back: [HistoryEntry], forward: [HistoryEntry]) {
        self.back = back
        self.forward = forward
    }

    /// Records that `current` is being left for a new location.
    public mutating func push(_ current: HistoryEntry) {
        back.append(current)
        // Back and Forward only move entries between the stacks, so this is the one place to trim.
        back.removeFirst(max(0, back.count - Self.limit))
        forward = []
    }

    /// `nil`, and nothing changes, when there is nowhere to go back to.
    public mutating func goBack(from current: HistoryEntry) -> HistoryEntry? {
        guard let entry = back.popLast() else { return nil }
        forward.append(current)
        return entry
    }

    /// `nil`, and nothing changes, when there is nowhere to go forward to.
    public mutating func goForward(from current: HistoryEntry) -> HistoryEntry? {
        guard let entry = forward.popLast() else { return nil }
        back.append(current)
        return entry
    }
}
