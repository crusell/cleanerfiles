import Foundation
import Observation

/// The settings of the app, shared by all windows (ui.md section 9.9).
@MainActor @Observable public final class SettingsModel {
    private static let showsParentFolderRowKey = "showsParentFolderRow"

    /// Whether a row ".." leads to the enclosing folder at the top of each pane.
    public var showsParentFolderRow: Bool {
        didSet { defaults?.set(showsParentFolderRow, forKey: Self.showsParentFolderRowKey) }
    }
    @ObservationIgnored private let defaults: UserDefaults?

    /// Without `defaults` nothing is stored.
    public init(_ defaults: UserDefaults? = nil) {
        self.defaults = defaults
        showsParentFolderRow = defaults?.bool(forKey: Self.showsParentFolderRowKey) ?? false
    }
}
