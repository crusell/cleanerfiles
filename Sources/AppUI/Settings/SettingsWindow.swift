import AppCore
import EngineProtocol
import SwiftUI

/// The Settings window (design-spec.md section 18.1), with the settings that something reads. Changes apply at once.
struct SettingsWindow: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, appearance, panes, transfers, connections, editing, terminal, shortcuts

        var id: Self { self }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .appearance: "paintbrush"
            case .panes: "rectangle.split.2x1"
            case .transfers: "arrow.up.arrow.down"
            case .connections: "network"
            case .editing: "pencil"
            case .terminal: "apple.terminal"
            case .shortcuts: "keyboard"
            }
        }
    }

    let windows: MainWindows

    var body: some View {
        TabView {
            ForEach(Tab.allCases) { tab in
                SettingsTabContent(tab: tab, windows: windows)
                    .tabItem { Label(SettingsTexts.title(of: tab), systemImage: tab.symbol) }
            }
        }
        .frame(width: 560)
    }
}

struct SettingsTabContent: View {
    let tab: SettingsWindow.Tab
    let windows: MainWindows

    var body: some View {
        // A list that scrolls, and no form.
        if tab == .shortcuts { ShortcutSettings(settings: windows.settings) } else { form }
    }

    private var form: some View {
        Form {
            switch tab {
            case .shortcuts: EmptyView()
            case .general: GeneralSettings(settings: windows.settings)
            case .appearance: AppearanceSettings(settings: windows.settings)
            case .panes: PaneSettings(settings: windows.settings)
            case .transfers: TransferSettings(settings: windows.settings)
            case .connections: ConnectionSettings(settings: windows.settings, windows: windows)
            case .editing: EditingSettings(settings: windows.settings)
            case .terminal: TerminalSettings(settings: windows.settings)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A pop-up button that also has the value that is set when that is none of `values`.
struct SettingsPicker<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let name: (Value) -> String

    init(
        _ key: String.LocalizationValue, _ selection: Binding<Value>, _ values: [Value],
        name: @escaping (Value) -> String
    ) {
        title = SettingsTexts.text(key)
        _selection = selection
        self.values = values
        self.name = name
    }

    static func choices(_ values: [Value], with selection: Value) -> [Value] {
        values.contains(selection) ? values : values + [selection]
    }

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(Self.choices(values, with: selection), id: \.self) { Text(verbatim: name($0)) }
        }
    }
}

private struct SettingsToggle: View {
    let title: String
    var detail: String?
    @Binding var isOn: Bool

    init(_ key: String.LocalizationValue, detail: String.LocalizationValue? = nil, _ isOn: Binding<Bool>) {
        title = SettingsTexts.text(key)
        self.detail = detail.map { SettingsTexts.text($0) }
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(verbatim: title)
            if let detail { Text(verbatim: detail) }
        }
    }
}

// MARK: - The tabs

private struct GeneralSettings: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Section {
            SettingsPicker("settings.newWindows", $settings.newWindows, SettingsModel.NewWindows.allCases) {
                SettingsTexts.name(of: $0)
            }
            SettingsPicker("settings.viewMode", $settings.viewMode, [.icons, .list, .columns]) {
                Command.setViewMode($0).title
            }
        }
        Section {
            SettingsToggle("settings.foldersFirst", $settings.foldersFirst)
            SettingsToggle("settings.showsHiddenFiles", $settings.showsHiddenFiles)
        }
        Section {
            SettingsPicker("settings.previewLimit", $settings.previewLimit, [1, 10, 50, 100, 500, 1_000]) {
                SettingsTexts.megabytes($0)
            }
        }
    }
}

private struct AppearanceSettings: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Section {
            SettingsPicker("settings.density", $settings.density, Density.allCases) { Command.setDensity($0).title }
                .pickerStyle(.segmented)
            SettingsPicker("settings.listTextSize", $settings.listTextSize, Array(WindowModel.listTextSizes)) {
                SettingsTexts.text("settings.points \($0)")
            }
            SettingsToggle("settings.showsParentFolderRow", $settings.showsParentFolderRow)
        }
        Section {
            SettingsPicker("settings.emphasis", $settings.emphasisesActivePane, [false, true]) {
                SettingsTexts.text($0 ? "settings.emphasis.strong" : "settings.emphasis.standard")
            }
        }
    }
}

private struct PaneSettings: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Section {
            SettingsToggle("settings.showsTabBar", $settings.showsTabBar)
            SettingsPicker("settings.springLoading", $settings.springLoadingDelay, [300, 600, 1_000, 2_000, nil]) {
                SettingsTexts.delay($0)
            }
        }
    }
}

private struct TransferSettings: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Section {
            SettingsPicker("settings.whenFileExists", $settings.whenFileExists, SettingsModel.filePolicies) {
                SettingsTexts.name(of: $0)
            }
            SettingsToggle("settings.preservesModified", $settings.preservesModified)
            SettingsToggle("settings.preservesPermissions", $settings.preservesPermissions)
            SettingsToggle(
                "settings.verifiesUploads", detail: "settings.verifiesUploads.detail", $settings.verifiesUploads)
            SettingsToggle(
                "settings.quarantines", detail: "settings.quarantines.detail", $settings.engine.quarantinesDownloads)
        }
        Section {
            SettingsPicker("settings.runningItems", $settings.engine.runningItems, Array(1...8)) { $0.formatted() }
            SettingsPicker("settings.transferSessions", $settings.transferSessions, Array(1...8)) { $0.formatted() }
            SpeedLimit(bytes: $settings.engine.speedLimit)
        }
        Section {
            SettingsToggle("settings.resumes", $settings.engine.resumesInterruptedTransfers)
            SettingsPicker(
                "settings.completed", $settings.engine.completedTransfers,
                [.keep, .removeOnQuit, .removeAfterOneHour]
            ) { SettingsTexts.name(of: $0) }
            SettingsPicker(
                "settings.cacheSize", $settings.engine.cacheSizeLimit, [1, 2, 5, 10, 20].map { $0 << 30 }
            ) { SettingsTexts.cacheSize($0) }
        }
    }
}

/// The switch, and the field for the limit while it is on.
private struct SpeedLimit: View {
    @Binding var bytes: UInt64?

    var body: some View {
        SettingsToggle(
            "settings.speedLimit",
            Binding(get: { bytes != nil }, set: { bytes = $0 ? SettingsTexts.bytes(kilobytes: 1_000) : nil }))
        if let bytes {
            LabeledContent(SettingsTexts.text("settings.speedLimit.value")) {
                TextField(
                    SettingsTexts.text("settings.speedLimit.value"),
                    value: Binding(
                        get: { Int(clamping: bytes / 1_000) },
                        set: { self.bytes = SettingsTexts.limit(kilobytes: $0, insteadOf: self.bytes) }),
                    format: .number
                )
                .labelsHidden()
                .frame(width: 90)
                Text(verbatim: SettingsTexts.text("settings.speedLimit.unit"))
            }
        }
    }
}

private struct ConnectionSettings: View {
    @Bindable var settings: SettingsModel
    let windows: MainWindows
    @State private var knownHosts: KnownHostsModel?

    var body: some View {
        Section {
            LabeledContent(
                SettingsTexts.text("settings.unknownHosts"), value: SettingsTexts.text("settings.unknownHosts.ask"))
            LabeledContent(SettingsTexts.text("settings.knownHosts")) {
                Button(SettingsTexts.text("settings.knownHosts.manage")) { knownHosts = windows.makeKnownHosts() }
            }
            SettingsToggle(
                "settings.warnsBeforeUnencrypted", detail: "settings.warnsBeforeUnencrypted.detail",
                $settings.warnsBeforeUnencrypted)
        }
        .sheet(item: $knownHosts) { KnownHostsSheet(model: $0) }
        Section {
            SettingsPicker(
                "settings.idle", $settings.engine.idleDisconnectSeconds, [300, 600, 1_800, 3_600, 14_400, nil]
            ) { SettingsTexts.duration($0) }
            SettingsPicker("settings.reconnect", $settings.engine.reconnectAttempts, [0, 1, 3, 6, 10, 20]) {
                $0 == 0 ? SettingsTexts.text("settings.never") : $0.formatted()
            }
            SettingsPicker("settings.keepAlive", $settings.engine.keepAliveSeconds, [10, 30, 60, 120, 300]) {
                SettingsTexts.duration($0)
            }
        }
    }
}

private struct TerminalSettings: View {
    @Bindable var settings: SettingsModel

    var body: some View {
        Section {
            SettingsToggle(
                "settings.confirmsTerminalPaste", detail: "settings.confirmsTerminalPaste.detail",
                $settings.confirmsTerminalPaste)
            SettingsToggle(
                "settings.serversWriteClipboard", detail: "settings.serversWriteClipboard.detail",
                $settings.serversWriteClipboard)
        }
    }
}

private struct EditingSettings: View {
    let settings: SettingsModel
    @State private var isChoosing = false
    @State private var isRefused = false

    var body: some View {
        Section {
            LabeledContent(SettingsTexts.text("settings.editor")) {
                Text(verbatim: settings.editor?.name ?? SettingsTexts.text("settings.editor.default"))
                Button(SettingsTexts.text("settings.editor.choose")) { isChoosing = true }
                if settings.editor != nil {
                    Button(SettingsTexts.text("settings.editor.useDefault")) { choose(nil) }
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } footer: {
            Text(verbatim: SettingsTexts.text("settings.editor.detail"))
        }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.application]) { result in
            guard case .success(let url) = result else { return }
            if let app = EditorApp(applicationAt: url) { choose(app) } else { isRefused = true }
        }
        .fileDialogDefaultDirectory(.applicationDirectory)
    }

    private var problem: String? {
        if isRefused { return SettingsTexts.text("settings.editor.refused") }
        guard let editor = settings.editor, editor.applicationURL == nil else { return nil }
        return SettingsTexts.text("settings.editor.missing \(editor.name)")
    }

    private func choose(_ app: EditorApp?) {
        isRefused = false
        settings.editor = app
    }
}
