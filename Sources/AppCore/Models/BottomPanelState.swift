/// The panel below the panes of a main window (ui.md section 1.3).
public struct BottomPanelState: Codable, Equatable, Sendable {
    /// M7-T06 adds the terminal.
    public enum Tab: String, Codable, Sendable { case transfers }

    /// nil while the panel is hidden.
    public var tab: Tab?
    /// In points, kept while the panel is hidden.
    public var height: Double

    /// The header of 34 points and seven rows of 30 (design-spec.md sections 2.5 and 12.2).
    public static let defaultHeight: Double = 34 + 7 * 30
    /// The header and two rows.
    public static let minimumHeight: Double = 34 + 2 * 30

    public init(tab: Tab? = nil, height: Double = defaultHeight) {
        self.tab = tab
        self.height = height
    }
}
