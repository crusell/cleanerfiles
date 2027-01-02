import AppCore
import AppKit
import EngineProtocol
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppUI

/// The Settings window, in windows that are never ordered in. The settings themselves are in `Unit_App_Settings`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SettingsWindow {
    private func texts(_ tab: SettingsWindow.Tab, _ fixture: ConnectionsFixture) -> [String] {
        NSWindow.neverShown(SettingsTabContent(tab: tab, windows: fixture.windows)).elements.texts
    }

    @Test("Each tab shows its settings, and no text is a key")
    func tabs() async throws {
        let fixture = try await ConnectionsFixture()
        let expected: [SettingsWindow.Tab: String] = [
            .general: "New windows open with", .appearance: "Emphasise the active pane",
            .panes: "Always show tab bar", .transfers: "When a file exists", .connections: "Unknown host keys",
            .editing: "Edit files with",
            .terminal: "Allow servers to write to the clipboard", .shortcuts: "Preset",
        ]
        for tab in SettingsWindow.Tab.allCases {
            let texts = texts(tab, fixture)
            let setting = try #require(expected[tab])
            #expect(texts.contains { $0.contains(setting) }, "\(tab): \(texts)")
            #expect(!texts.contains { $0.hasPrefix("settings.") || $0.hasPrefix("prepared.") })
            #expect(!SettingsTexts.title(of: tab).hasPrefix("settings."))
        }
        #expect(texts(.connections, fixture).contains { $0.contains("Always ask") })
    }

    @Test("The field for the speed limit shows while there is a limit")
    func speedLimit() async throws {
        let fixture = try await ConnectionsFixture()
        #expect(!texts(.transfers, fixture).contains { $0.contains("KB/s") })
        fixture.windows.settings.engine.speedLimit = 1_000_000
        #expect(texts(.transfers, fixture).contains { $0.contains("KB/s") })
        #expect(SettingsTexts.bytes(kilobytes: 250) == 250_000)
        #expect(SettingsTexts.bytes(kilobytes: 0) == 1_000 && SettingsTexts.bytes(kilobytes: -5) == 1_000)
        #expect(SettingsTexts.bytes(kilobytes: .max) == 100_000_000_000)
        // The field can end its editing when the switch has just removed it.
        #expect(SettingsTexts.limit(kilobytes: 500, insteadOf: 1_000_000) == 500_000)
        #expect(SettingsTexts.limit(kilobytes: 500, insteadOf: nil) == nil)
    }

    @Test("The Editing tab names the chosen app, and warns when it is no longer on the Mac")
    func editor() async throws {
        let fixture = try await ConnectionsFixture()
        #expect(texts(.editing, fixture).contains("Default app for each kind of file"))
        fixture.windows.settings.editor = EditorApp(bundleID: "com.apple.TextEdit", name: "TextEdit")
        #expect(texts(.editing, fixture).contains("TextEdit"))
        #expect(!texts(.editing, fixture).contains { $0.contains("no longer on this Mac") })
        fixture.windows.settings.editor = EditorApp(bundleID: "test.no-such-app", name: "Gone")
        #expect(texts(.editing, fixture).contains { $0.contains("Gone is no longer on this Mac") })
    }

    @Test("A value that is not among the choices is one of them while it is set")
    func otherValue() {
        #expect(SettingsPicker.choices([1, 10], with: 10) == [1, 10])
        #expect(SettingsPicker.choices([1, 10], with: 7) == [1, 10, 7])
    }

    @Test("Every value has a name of its own")
    func names() {
        let policies = SettingsModel.filePolicies.map { SettingsTexts.name(of: $0) }
        #expect(Set(policies).count == 5)
        let point = Locale.current.decimalSeparator ?? "."
        #expect(SettingsTexts.delay(600) == "0\(point)6 seconds" && SettingsTexts.delay(1_000) == "1 second")
        #expect(SettingsTexts.delay(nil) == "Never" && SettingsTexts.duration(nil) == "Never")
        #expect(SettingsTexts.duration(1_800) == "30 minutes" && SettingsTexts.duration(3_600) == "1 hour")
        #expect(SettingsTexts.megabytes(50) == "50 MB" && SettingsTexts.cacheSize(2 << 30) == "2 GB")
    }

    @Test("The sheet of the known hosts reads the list, and says when there are none")
    func knownHosts() async throws {
        let fixture = try await ConnectionsFixture()
        let model = try #require(fixture.windows.makeKnownHosts())
        fixture.engine.answer = { _ in .knownHosts([]) }
        await model.load()
        let panel = NSWindow.neverShown(KnownHostsSheet(model: model))
        #expect(panel.elements.texts.contains { $0.contains("No Known Hosts") })
        #expect(!panel.elements.texts.contains { $0.contains("could not be read") })

        fixture.engine.answer = { _ in throw VFSError.connectionLost }
        await model.load()
        try await wait("The error") { panel.elements.texts.contains { $0.contains("could not be read") } }
    }

    @Test("The button opens the sheet of the known hosts once, and Done closes it")
    func manageKnownHosts() async throws {
        let fixture = try await ConnectionsFixture()
        fixture.engine.answer = { _ in .knownHosts([]) }
        let window = NSWindow.neverShown(SettingsTabContent(tab: .connections, windows: fixture.windows))
        // A sheet needs a window that is on the screen.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        try window.elements.press(button: "Manage Known Hosts…")
        try await wait("The sheet") { window.attachedSheet?.elements.hasButton("Done") == true }
        window.attachedSheet?.alphaValue = 0
        #expect(window.sheets.count == 1)
        try window.attachedSheet?.elements.press(button: "Done")
        try await wait("The end of the sheet") { window.sheets.isEmpty }
        for _ in 0..<50 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.sheets.isEmpty)
    }

    @Test("The question names the number of hosts")
    func question() {
        #expect(SettingsTexts.text("knownHosts.confirm \(1)") == "Forget the key of this host?")
        #expect(SettingsTexts.text("knownHosts.confirm \(3)") == "Forget the keys of 3 hosts?")
    }

    @Test("Settings… works without a main window")
    func menuItem() {
        #expect(MenuItems(menu: .app, window: nil, settings: SettingsModel()) { _ in }.state(of: .settings) == .enabled)
    }
}
