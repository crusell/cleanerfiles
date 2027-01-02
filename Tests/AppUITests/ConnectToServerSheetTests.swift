import AppCore
import AppKit
import ConnectionStore
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppUI

/// The main window as it is built, outside every screen, so that a sheet of it can be presented.
@MainActor private final class Shown {
    let window: NSWindow

    init(_ main: MainWindow) {
        NSApplication.shared.setActivationPolicy(.prohibited)
        window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 600), styleMask: .titled,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentViewController = NSHostingController(rootView: MainWindowView(window: main, others: { [] }))
        window.setContentSize(NSSize(width: 900, height: 600))
        window.orderBack(nil)
    }

    var sheet: NSWindow? { window.attachedSheet }

    func close() {
        if let sheet { window.endSheet(sheet) }
        window.contentViewController = nil
        window.close()
    }
}

extension NSWindow {
    fileprivate var textField: NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        return contentView.flatMap(find)
    }

    /// Key by key, as typed into the field.
    fileprivate func typeAddress(_ text: String) throws -> NSTextView {
        layoutIfNeeded()
        let field = try #require(textField)
        if field.currentEditor() == nil { #expect(makeFirstResponder(field)) }
        let editor = try #require(field.currentEditor() as? NSTextView)
        for character in text { editor.insertText(String(character), replacementRange: editor.selectedRange()) }
        return editor
    }

    fileprivate var checkBox: AccessibleElement? {
        elements.first { $0.role == .checkBox && $0.texts.contains("Save to Connections") }
    }
}

private func server(_ name: String) -> ConnectionSpec {
    var spec = ConnectionSpec(protocol: .sftp, host: "\(name).example.com")
    spec.name = name
    return spec
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_QuickConnectSheet {
    private func connects(_ fixture: ConnectionsFixture) -> [ConnectionSpec] {
        fixture.engine.requests.compactMap { if case .connect(let spec, _) = $0 { spec } else { nil } }
    }

    private func saved(_ names: [String], in fixture: ConnectionsFixture) async throws -> [ConnectionSpec] {
        let library = try #require(await fixture.list.library.value)
        let specs = names.map(server)
        for spec in specs { try await library.save(spec) }
        let remote = try #require(fixture.window.remote)
        try await wait("The saved connections") { remote.saved.count == names.count }
        return specs
    }

    private func open(_ shown: Shown, _ fixture: ConnectionsFixture) async throws -> NSWindow {
        fixture.window.model.perform(.connectToServer)
        try await wait("The sheet") { shown.sheet?.textField != nil }
        return try #require(shown.sheet)
    }

    @Test("Command-K shows the sheet, and while it is open only four commands are enabled")
    func commandK() async throws {
        let fixture = try await ConnectionsFixture()
        let model = fixture.window.model
        #expect(KeyBindingTable.cleaner.chords(for: .connectToServer).first?.symbols == "⌘K")
        let shown = Shown(fixture.window)
        defer { shown.close() }
        let sheet = try await open(shown, fixture)
        try await wait("The window knows of it") { model.hasSheet }
        let enabled = MenuBar.Menu.allCases.flatMap { MenuBar.groups(in: $0).joined() }.flatMap { item -> [Command] in
            switch item {
            case .command(let command): [command]
            case .submenu(_, let commands): commands
            }
        }.filter { model.menuState(of: $0).isEnabled }
        #expect(Set(enabled) == [.newWindow, .connections, .help, .keyboardShortcuts])
        try sheet.elements.press(button: "Cancel")
        try await wait("Closed") { shown.sheet == nil && model.connectSheet == nil }
        #expect(connects(fixture).isEmpty)
    }

    @Test("A typed password never stays in the field, and Command-Z does not bring it back")
    func password() async throws {
        let model = QuickConnectModel { [] }
        let panel = NSWindow.neverShown(ConnectToServerSheet(model: model, connect: {}, cancel: {}))
        let editor = try panel.typeAddress("sftp://user:s@secret@host")
        let field = try #require(panel.textField)
        #expect(field.stringValue == "sftp://user@host" && editor.string == "sftp://user@host")
        #expect(model.text == "sftp://user@host")
        #expect(!editor.allowsUndo)
        editor.undoManager?.undo()
        #expect(!field.stringValue.contains("secret"))
    }

    @Test("Up and Down move the selection while the field has the focus")
    func arrows() throws {
        let specs = [server("alpha"), server("beta")]
        let model = QuickConnectModel { specs }
        let panel = NSWindow.neverShown(ConnectToServerSheet(model: model, connect: {}, cancel: {}))
        panel.layoutIfNeeded()
        let field = try #require(panel.textField)
        #expect(panel.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(model.selection == specs[0].id)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        #expect(model.selection == specs[1].id)
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        #expect(model.selection == specs[1].id)
        editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
        #expect(model.selection == specs[0].id)
    }

    @Test("Connect is dimmed without a choice, the messages do not repeat the text, and the check box is for a URL")
    func contents() async throws {
        let model = QuickConnectModel { [] }
        var connected = 0
        let panel = NSWindow.neverShown(
            ConnectToServerSheet(model: model, connect: { connected += 1 }, cancel: {}))
        try panel.elements.press(button: "Connect")
        #expect(connected == 0 && panel.checkBox == nil)
        model.text = "gopher://host"
        try await wait("Unsupported") { panel.elements.texts.contains(ConnectToServerSheet.message(for: model.input)!) }
        #expect(panel.checkBox == nil)
        model.text = "sftp://host:99999"
        try await wait("Invalid") { panel.elements.texts.contains(ConnectToServerSheet.message(for: model.input)!) }
        #expect(!ConnectToServerSheet.message(for: model.input)!.contains("99999"))
        model.text = "sftp://host"
        try await wait("The check box") { panel.checkBox != nil }
        #expect(!model.saves && ConnectToServerSheet.message(for: model.input) == nil)
        try panel.elements.press(button: "Connect")
        #expect(connected == 1)
    }

    @Test("Return opens the selected saved connection, once the sheet has gone")
    func returnOpensSaved() async throws {
        let fixture = try await ConnectionsFixture()
        let specs = try await saved(["alpha", "beta"], in: fixture)
        let shown = Shown(fixture.window)
        defer { shown.close() }
        // The engine is asked only once the window has no sheet.
        let sheetsAtConnect = Recorder<Bool>()
        let window = WeakWindow(shown.window)
        fixture.engine.answer = { request in
            if case .connect = request {
                let read: @MainActor () -> Void = { sheetsAtConnect.append(window.value?.attachedSheet != nil) }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(read)
                } else {
                    DispatchQueue.main.sync { MainActor.assumeIsolated(read) }
                }
            }
            return .done
        }
        let sheet = try await open(shown, fixture)
        try await wait("The list") { fixture.window.model.connectSheet?.matches.count == 2 }
        let field = try #require(sheet.textField)
        #expect(sheet.makeFirstResponder(field))
        try #require(field.currentEditor() as? NSTextView).doCommand(by: #selector(NSResponder.moveDown(_:)))
        sheet.pressReturn()
        try await wait("Connected") { !connects(fixture).isEmpty && !sheetsAtConnect.values.isEmpty }
        #expect(connects(fixture).map(\.id) == [specs[1].id])
        #expect(sheetsAtConnect.values == [false])
        #expect(shown.sheet == nil && fixture.window.model.connectSheet == nil)
        let model = fixture.window.model
        try await wait("The pane") {
            model.pane(model.activePane).currentTab.location.fileSystem == .connection(specs[1].id)
        }
    }

    @Test("Return opens a URL, and it is saved only with the check box")
    func returnOpensURL() async throws {
        let fixture = try await ConnectionsFixture()
        let shown = Shown(fixture.window)
        defer { shown.close() }
        for (host, saves) in [("once.example.com", false), ("kept.example.com", true)] {
            let sheet = try await open(shown, fixture)
            _ = try sheet.typeAddress("sftp://user:secret@\(host)")
            try await wait("The check box") { sheet.checkBox != nil }
            if saves { fixture.window.model.connectSheet?.saves = true }
            sheet.pressReturn()
            try await wait("Connected") { connects(fixture).last?.host == host && shown.sheet == nil }
            #expect(connects(fixture).last?.user == "user")
        }
        #expect(connects(fixture).count == 2)
        // The first one has had its chance to be stored by then.
        let deadline = ContinuousClock.now + .seconds(20)
        while try await fixture.stored().isEmpty {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await fixture.stored().map(\.host) == ["kept.example.com"])
    }

    @Test("The items of Favourite Servers have the names of the connections")
    func favourites() async throws {
        let fixture = try await ConnectionsFixture()
        let library = try #require(await fixture.list.library.value)
        for name in ["alpha", "beta"] {
            var spec = server(name)
            spec.isFavourite = true
            try await library.save(spec)
        }
        let remote = try #require(fixture.window.remote)
        try await wait("Saved") { remote.saved.count == 2 }
        let model = fixture.window.model
        let hosting = NSHostingMenu(
            rootView: MenuItems(menu: .server, window: model, settings: model.settings) { _ in })
        hosting.update()
        let submenu = try #require(
            hosting.items.first { $0.title == Command.title(for: "server.connect") }?.submenu)
        #expect(submenu.items.map(\.title) == ["\u{2068}alpha\u{2069}", "\u{2068}beta\u{2069}"])
    }
}

private struct WeakWindow: @unchecked Sendable {
    weak var value: NSWindow?

    init(_ value: NSWindow) { self.value = value }
}
