/// How a window shows its two panes. `single` shows only the active one.
public enum PaneLayout: Hashable, Sendable {
    case sideBySide, stacked, single
}

public enum PaneSide: Hashable, Sendable {
    case first, second

    public var other: PaneSide {
        self == .first ? .second : .first
    }
}
