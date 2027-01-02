import AppCore
import EngineProtocol
import Foundation

enum SettingsTexts {
    static func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

    static func title(of tab: SettingsWindow.Tab) -> String {
        switch tab {
        case .general: text("settings.tab.general")
        case .appearance: text("settings.tab.appearance")
        case .panes: text("settings.tab.panes")
        case .transfers: text("settings.tab.transfers")
        case .connections: text("settings.tab.connections")
        case .editing: text("settings.tab.editing")
        case .terminal: text("settings.tab.terminal")
        case .shortcuts: text("settings.tab.shortcuts")
        }
    }

    static func name(of preset: ShortcutPreset) -> String {
        switch preset {
        case .cleaner: text("shortcuts.preset.cleaner")
        case .finder: text("shortcuts.preset.finder")
        case .commander: text("shortcuts.preset.commander")
        }
    }

    static func text(_ problem: ShortcutsModel.Problem) -> String {
        switch problem {
        case .cannotBeUsed(let chord): text("shortcuts.cannotBeUsed \(chord.symbols)")
        case .used(let chord, let command): text("shortcuts.used \(chord.symbols) \(command.title)")
        }
    }

    static func name(of value: SettingsModel.NewWindows) -> String {
        switch value {
        case .lastSession: text("settings.newWindows.lastSession")
        case .homeFolders: text("settings.newWindows.homeFolders")
        }
    }

    /// As in the Prepared section of the transfer panel.
    static func name(of policy: ConflictPolicy) -> String {
        switch policy {
        case .ask, .resume: text("prepared.policy.ask")
        case .skip: text("prepared.policy.skip")
        case .overwrite: text("prepared.policy.replace")
        case .overwriteIfNewer: text("prepared.policy.replaceIfNewer")
        case .keepBoth: text("prepared.policy.keepBoth")
        }
    }

    static func name(of value: EngineSettings.CompletedTransfers) -> String {
        switch value {
        case .keep: text("settings.completed.keep")
        case .removeOnQuit: text("settings.completed.onQuit")
        case .removeAfterOneHour: text("settings.completed.afterOneHour")
        }
    }

    static func megabytes(_ number: Int) -> String { (Int64(number) * 1_000_000).formatted(.byteCount(style: .file)) }

    static func cacheSize(_ bytes: UInt64) -> String { Int64(clamping: bytes).formatted(.byteCount(style: .memory)) }

    /// Of a drag, in milliseconds.
    static func delay(_ milliseconds: Int?) -> String {
        guard let milliseconds else { return text("settings.springLoading.off") }
        return Duration.milliseconds(milliseconds).formatted(
            .units(allowed: [.seconds], width: .wide, fractionalPart: .show(length: milliseconds % 1_000 == 0 ? 0 : 1)))
    }

    static func duration(_ seconds: Int?) -> String {
        guard let seconds else { return text("settings.never") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    /// Of what is typed: at least 1 KB/s, because 0 would stop every transfer.
    static func bytes(kilobytes: Int) -> UInt64 { UInt64(min(max(kilobytes, 1), 100_000_000)) * 1_000 }

    /// nil while there is no limit: what is typed does not turn it on.
    static func limit(kilobytes: Int, insteadOf old: UInt64?) -> UInt64? {
        old == nil ? nil : bytes(kilobytes: kilobytes)
    }
}
