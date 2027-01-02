import EngineProtocol
import Foundation
import Observation

/// The settings of the app, shared by all windows (ui.md section 9.9). Each is stored when it changes, and whoever needs
/// one reads it here at the time.
@MainActor @Observable public final class SettingsModel {
    public enum NewWindows: String, CaseIterable, Sendable {
        case lastSession, homeFolders
    }

    // MARK: - General

    /// What the app opens when it is launched.
    public var newWindows: NewWindows { didSet { store(newWindows, .newWindows) } }
    /// Of a new tab.
    public var viewMode: ViewMode { didSet { store(viewMode, .viewMode) } }
    public var foldersFirst: Bool { didSet { store(foldersFirst, .foldersFirst) } }
    /// As for `density`.
    public var showsHiddenFiles: Bool { didSet { store(showsHiddenFiles, .showsHiddenFiles) } }
    /// In MB. A larger file on a server is fetched for a preview only when the user asks for it.
    public var previewLimit: Int { didSet { store(previewLimit, .previewLimit) } }

    // MARK: - Appearance

    /// Of a new window. A change is for the open ones too, and each can then go its own way with the View menu.
    public var density: Density { didSet { store(density, .density) } }
    /// In points, one of `WindowModel.listTextSizes`. As for `density`.
    public var listTextSize: Int { didSet { store(listTextSize, .listTextSize) } }
    /// Whether a row ".." leads to the enclosing folder at the top of each pane.
    public var showsParentFolderRow: Bool { didSet { store(showsParentFolderRow, .showsParentFolderRow) } }
    /// The accent rule on the active pane, also without Increase Contrast.
    public var emphasisesActivePane: Bool { didSet { store(emphasisesActivePane, .emphasisesActivePane) } }

    // MARK: - Panes

    /// Also with one tab. As for `density`.
    public var showsTabBar: Bool { didSet { store(showsTabBar, .showsTabBar) } }
    /// In milliseconds. nil when nothing opens under a drag.
    public var springLoadingDelay: Int? { didSet { store(springLoadingDelay, .springLoadingDelay) } }

    // MARK: - Transfers

    /// For copies and moves. One of `filePolicies`.
    public var whenFileExists: ConflictPolicy { didSet { store(whenFileExists, .whenFileExists) } }
    public nonisolated static let filePolicies: [ConflictPolicy] = [
        .ask, .skip, .overwriteIfNewer, .overwrite, .keepBoth,
    ]
    /// Of a new connection, which can change it.
    public var transferSessions: Int { didSet { store(transferSessions, .transferSessions) } }
    public var verifiesUploads: Bool { didSet { store(verifiesUploads, .verifiesUploads) } }
    public var preservesModified: Bool { didSet { store(preservesModified, .preservesModified) } }
    public var preservesPermissions: Bool { didSet { store(preservesPermissions, .preservesPermissions) } }

    // MARK: - Connections

    /// Before a password goes unencrypted (security.md section 7.4).
    public var warnsBeforeUnencrypted: Bool { didSet { store(warnsBeforeUnencrypted, .warnsBeforeUnencrypted) } }

    /// Those that the engine applies, for Transfers and Connections. `AppEngine` sends all of them when one changes.
    public var engine: EngineSettings {
        didSet {
            store(engine.runningItems, .runningItems)
            store(engine.speedLimit.map { Int(clamping: $0) }, .speedLimit)
            store(engine.resumesInterruptedTransfers, .resumesInterruptedTransfers)
            store(engine.completedTransfers, .completedTransfers)
            store(Int(clamping: engine.cacheSizeLimit), .cacheSizeLimit)
            store(engine.quarantinesDownloads, .quarantinesDownloads)
            store(engine.keepAliveSeconds, .keepAliveSeconds)
            store(engine.reconnectAttempts, .reconnectAttempts)
            store(engine.idleDisconnectSeconds, .idleDisconnectSeconds)
        }
    }

    // MARK: - Editing

    /// The app for Edit in External Editor. nil for the one that edits files of the kind by default.
    public var editor: EditorApp? { didSet { store(editor, .editor) } }

    // MARK: - Terminal

    /// Before a text of more than one line is pasted.
    public var confirmsTerminalPaste: Bool { didSet { store(confirmsTerminalPaste, .confirmsTerminalPaste) } }
    /// Whether a server may put text on the clipboard. None can read it (security.md section 15).
    public var serversWriteClipboard: Bool { didSet { store(serversWriteClipboard, .serversWriteClipboard) } }

    // MARK: - Shortcuts

    public var shortcutPreset: ShortcutPreset {
        didSet {
            store(shortcutPreset, .shortcutPreset)
            shortcuts = KeyBindingTable(shortcutPreset, overrides: shortcutOverrides)
        }
    }
    /// What the user has changed. Without chords the command has no shortcut.
    var shortcutOverrides: [Command: [KeyChord]] {
        didSet {
            store(shortcutOverrides, .shortcutOverrides)
            shortcuts = KeyBindingTable(shortcutPreset, overrides: shortcutOverrides)
        }
    }
    /// The shortcuts that count now. Kept, because every item of the menus asks for its own.
    public private(set) var shortcuts: KeyBindingTable

    @ObservationIgnored private let defaults: UserDefaults?

    /// Without `defaults` nothing is stored.
    public init(_ defaults: UserDefaults? = nil) {
        self.defaults = defaults
        func value<Value>(_ key: SettingKey<Value>) -> Value { defaults?.value(key) ?? key.standard }
        newWindows = value(.newWindows)
        viewMode = value(.viewMode)
        foldersFirst = value(.foldersFirst)
        showsHiddenFiles = value(.showsHiddenFiles)
        previewLimit = value(.previewLimit)
        density = value(.density)
        listTextSize = value(.listTextSize)
        showsParentFolderRow = value(.showsParentFolderRow)
        emphasisesActivePane = value(.emphasisesActivePane)
        showsTabBar = value(.showsTabBar)
        springLoadingDelay = value(.springLoadingDelay)
        whenFileExists = value(.whenFileExists)
        transferSessions = value(.transferSessions)
        verifiesUploads = value(.verifiesUploads)
        preservesModified = value(.preservesModified)
        preservesPermissions = value(.preservesPermissions)
        warnsBeforeUnencrypted = value(.warnsBeforeUnencrypted)
        editor = value(.editor)
        confirmsTerminalPaste = value(.confirmsTerminalPaste)
        serversWriteClipboard = value(.serversWriteClipboard)
        let (preset, overrides) = (value(.shortcutPreset), value(.shortcutOverrides))
        shortcutPreset = preset
        shortcutOverrides = overrides
        shortcuts = KeyBindingTable(preset, overrides: overrides)
        var engine = EngineSettings()
        engine.runningItems = value(.runningItems)
        engine.speedLimit = value(.speedLimit).map(UInt64.init)
        engine.resumesInterruptedTransfers = value(.resumesInterruptedTransfers)
        engine.completedTransfers = value(.completedTransfers)
        engine.cacheSizeLimit = UInt64(value(.cacheSizeLimit))
        engine.quarantinesDownloads = value(.quarantinesDownloads)
        engine.keepAliveSeconds = value(.keepAliveSeconds)
        engine.reconnectAttempts = value(.reconnectAttempts)
        engine.idleDisconnectSeconds = value(.idleDisconnectSeconds)
        self.engine = engine
    }

    private func store<Value>(_ value: Value, _ key: SettingKey<Value>) { defaults?.set(value, key) }
}

// MARK: - The keys

extension SettingKey where Value == Bool {
    static var foldersFirst: Self { Self("foldersFirst", true) }
    static var showsHiddenFiles: Self { Self("showsHiddenFiles", false) }
    static var showsParentFolderRow: Self { Self("showsParentFolderRow", false) }
    static var emphasisesActivePane: Self { Self("emphasisesActivePane", false) }
    static var showsTabBar: Self { Self("showsTabBar", false) }
    static var verifiesUploads: Self { Self("transfers.verifiesUploads", false) }
    static var preservesModified: Self { Self("transfers.preservesModified", true) }
    static var preservesPermissions: Self { Self("transfers.preservesPermissions", false) }
    static var warnsBeforeUnencrypted: Self { Self("connections.warnsBeforeUnencrypted", true) }
    static var confirmsTerminalPaste: Self { Self("terminal.confirmsPaste", true) }
    static var serversWriteClipboard: Self { Self("terminal.serversWriteClipboard", false) }
    static var resumesInterruptedTransfers: Self { Self("transfers.resumesInterrupted", true) }
    static var quarantinesDownloads: Self { Self("transfers.quarantinesDownloads", true) }
}

extension SettingKey where Value == Int {
    static var previewLimit: Self { Self("previewLimit", 50, in: 1...100_000) }
    static var listTextSize: Self { Self("listTextSize", 13, in: WindowModel.listTextSizes) }
    static var transferSessions: Self { Self("connections.transferSessions", 4, in: 1...8) }
    static var runningItems: Self { Self("transfers.runningItems", 4, in: 1...8) }
    /// transfers.md section 15
    static var cacheSizeLimit: Self { Self("transfers.cacheSizeLimit", 2 << 30, in: 256 << 20...50 << 30) }
    static var keepAliveSeconds: Self { Self("connections.keepAliveSeconds", 30, in: 1...3600) }
    static var reconnectAttempts: Self { Self("connections.reconnectAttempts", 6, in: 0...100) }
}

extension SettingKey where Value == Int? {
    static var springLoadingDelay: Self { Self("springLoadingDelay", 600, in: 100...5000) }
    static var speedLimit: Self { Self("transfers.speedLimit", nil, in: 1...Int.max) }
    static var idleDisconnectSeconds: Self { Self("connections.idleDisconnectSeconds", 1800, in: 60...86400) }
}

extension SettingKey where Value == ShortcutPreset {
    static var shortcutPreset: Self { Self("shortcuts.preset", .cleaner, among: Value.allCases) }
}

extension SettingKey where Value == [Command: [KeyChord]] {
    static var shortcutOverrides: Self { Self("shortcuts.overrides") }
}

extension SettingKey where Value == SettingsModel.NewWindows {
    static var newWindows: Self { Self("newWindows", .lastSession, among: Value.allCases) }
}

extension SettingKey where Value == EditorApp? {
    static var editor: Self { Self("editing.editor") }
}

extension SettingKey where Value == ViewMode {
    static var viewMode: Self { Self("viewMode", .list, among: [.list, .columns, .icons]) }
}

extension SettingKey where Value == Density {
    static var density: Self { Self("density", .regular, among: Value.allCases) }
}

extension SettingKey where Value == ConflictPolicy {
    static var whenFileExists: Self { Self("transfers.whenFileExists", .ask, among: SettingsModel.filePolicies) }
}

extension SettingKey where Value == EngineSettings.CompletedTransfers {
    static var completedTransfers: Self {
        Self("transfers.completed", .keep, among: [.keep, .removeOnQuit, .removeAfterOneHour])
    }
}
