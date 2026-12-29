/// How a window shows its two panes. `single` shows only the active one.
public enum PaneLayout: String, Codable, Sendable {
    case sideBySide, stacked, single
}

public enum PaneSide: String, Codable, Sendable {
    case first, second

    public var other: PaneSide {
        self == .first ? .second : .first
    }
}
