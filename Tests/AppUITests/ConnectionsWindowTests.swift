import AppCore
import AppKit
import ConnectionStore
import EngineProtocol
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppUI

/// The Connections window in a window that is never ordered in.
@MainActor private func screen(_ view: some View) -> NSPanel {
    let panel = NSWindow.neverShown(view.frame(width: 900, height: 640))
    panel.layoutIfNeeded()
    return panel
}

/// The texts of the rows of the list. A window that is never shown makes no rows by itself.
@MainActor private func rows(of panel: NSPanel) -> [String] {
    panel.layoutIfNeeded()
    func table(_ view: NSView) -> NSTableView? {
        view as? NSTableView ?? view.subviews.lazy.compactMap(table).first
    }
    guard let table = panel.contentView.flatMap(table) else { return [] }
    return (0..<table.numberOfRows).flatMap { row -> [String] in
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { return [] }
        cell.layoutSubtreeIfNeeded()
        AccessibleElement.startAssistiveApp()
        return AccessibleElement.all(in: [cell]).texts
    }
}

private func server(
    _ name: String, _ protocol: ConnectionProtocol = .sftp, user: String? = nil, group: UUID? = nil
) -> ConnectionSpec {
    var spec = ConnectionSpec(name: name, protocol: `protocol`, host: "\(name).example.org")
    spec.user = user
    spec.groupID = group
    return spec
}

@MainActor
private func save(_ specs: [ConnectionSpec], groups: [ConnectionGroup] = [], in fixture: ConnectionsFixture)
    async throws
{
    let library = try #require(await fixture.list.library.value)
    for group in groups { try await library.save(group) }
    for spec in specs { try await library.save(spec) }
    try await wait("The connections in the list") {
        specs.allSatisfy { fixture.list.connection($0.id) != nil }
    }
}

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionsWindow {
    @Test("The list has a section for each group, a row for each connection, and the search filters them")
    func rowsGroupsAndSearch() async throws {
        let fixture = try await ConnectionsFixture()
        let group = ConnectionGroup(name: "Production")
        try await save(
            [server("web", user: "deploy", group: group.id), server("backup", .scp)], groups: [group], in: fixture)
        let panel = screen(ConnectionsWindow(windows: fixture.windows))
        func shows(_ text: String) -> Bool { rows(of: panel).contains { $0.contains(text) } }

        try await wait("The rows") { shows("web") && shows("backup") }
        #expect(shows("Production"))
        #expect(shows("SFTP · \u{2068}deploy\u{2069}"))
        #expect(rows(of: panel).contains("SCP"))
        #expect(shows("Not connected"))

        fixture.list.filter = "back"
        try await wait("The filtered rows") { !shows("web") }
        #expect(shows("backup"))
        #expect(!shows("Production"))
    }

    @Test("A name is shown as plain text: nothing in it can break or reorder the row")
    func hostileName() {
        let detail = ConnectionListTexts.detail(server("a", user: "u\u{202E}x\n"))
        #expect(!detail.contains("\u{202E}"))
        #expect(!detail.contains("\n"))
    }

    @Test("With nothing saved the list offers Add Connection and Import…, and the editor area is empty")
    func empty() async throws {
        let fixture = try await ConnectionsFixture()
        let panel = screen(ConnectionsWindow(windows: fixture.windows))
        try await wait("The empty state") { panel.elements.texts.contains("No Connections") }
        let elements = panel.elements
        #expect(elements.texts.contains("Add a server, or import hosts from ~/.ssh/config."))
        #expect(elements.hasButton("Import…"))

        try elements.press(button: "Add Connection")
        try await wait("The editor of a new connection") { fixture.model.editor?.draft.protocol == .sftp }
        #expect(fixture.list.contents.connections.isEmpty)
    }

    @Test("A library that cannot be read is said to be so")
    func texts() {
        #expect(ConnectionListTexts.text("connections.unreadable") != "connections.unreadable")
    }

    @Test("Each state of a connection has a symbol of its own shape and a text")
    func statusMarks() {
        let marks = [
            ConnectionListTexts.status(nil, isBusy: false),
            ConnectionListTexts.status(.disconnected(.idle), isBusy: false),
            ConnectionListTexts.status(.disconnected(.failed(.connectionLost)), isBusy: false),
            ConnectionListTexts.status(.connecting, isBusy: false),
            ConnectionListTexts.status(nil, isBusy: true),
            ConnectionListTexts.status(.reconnecting(attempt: 2), isBusy: false),
            ConnectionListTexts.status(.connected, isBusy: false),
        ]
        #expect(
            marks.map(\.text) == [
                "Not connected", "Not connected", "Connection failed", "Connecting", "Connecting", "Reconnecting",
                "Connected",
            ])
        #expect(marks.map(\.colour) == [.secondary, .secondary, .red, .orange, .orange, .orange, .green])
        // State is not told by colour alone.
        #expect(Set(marks.map(\.symbol)).count == 5)
        for mark in marks { #expect(NSImage(systemSymbolName: mark.symbol, accessibilityDescription: nil) != nil) }
        for `protocol` in ConnectionProtocol.allCases {
            let symbol = ConnectionListTexts.symbol(`protocol`)
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
        }
    }

    @Test("Delete asks first, and says that the saved password goes too")
    func delete() async throws {
        let fixture = try await ConnectionsFixture()
        let (first, second) = (server("one"), server("two"))
        try await save([first, second], in: fixture)
        let actions = ConnectionListActions(model: fixture.model)

        actions.requestDelete([first.id])
        #expect(actions.deleting == [first.id])
        #expect(try await fixture.stored().count == 2)
        #expect(ConnectionListTexts.deleteTitle([first.id], in: fixture.list) == "Delete “\u{2068}one\u{2069}”?")
        #expect(ConnectionListTexts.deleteMessage(1).contains("saved password"))
        #expect(ConnectionListTexts.deleteTitle([first.id, second.id], in: fixture.list) == "Delete 2 connections?")
        #expect(ConnectionListTexts.deleteMessage(2).contains("saved passwords"))

        await actions.confirmDelete(try #require(actions.deleting))
        #expect(actions.deleting == nil)
        #expect(try await fixture.stored().map(\.id) == [second.id])

        actions.requestDelete([])
        #expect(actions.deleting == nil)
    }

    @Test("A new group and a new name are stored, and an empty name is not")
    func groups() async throws {
        let fixture = try await ConnectionsFixture()
        let actions = ConnectionListActions(model: fixture.model)
        actions.requestNewGroup()
        actions.name = "  Production "
        await actions.confirmName(try #require(actions.naming))
        let group = try #require(fixture.list.contents.groups.first)
        #expect(group.name == "Production")
        actions.requestRename(group)
        actions.name = " "
        await actions.confirmName(try #require(actions.naming))
        #expect(fixture.list.contents.groups.map(\.name) == ["Production"])
        #expect(actions.naming == nil)
    }

    @Test("A drop among filtered rows lands before the row that it was dropped on")
    func dropping() async throws {
        let fixture = try await ConnectionsFixture()
        let group = ConnectionGroup(name: "G")
        let (a, b, c) = (server("q1", group: group.id), server("b", group: group.id), server("q2", group: group.id))
        let other = server("q3")
        try await save([a, b, c, other], groups: [group], in: fixture)
        let actions = ConnectionListActions(model: fixture.model)
        fixture.list.filter = "q"

        await actions.drop([other.id.uuidString, "text from elsewhere"], into: group.id, before: 1)
        #expect(fixture.list.contents.connections(in: group.id).map(\.name) == ["q1", "b", "q3", "q2"])
        // A drop on a header goes to the end.
        await actions.drop([a.id.uuidString], into: nil, before: nil)
        #expect(fixture.list.contents.connections(in: nil).map(\.name) == ["q1"])
    }

    @Test("Connections that are dragged together keep their order, before the first row that is not one of them")
    func droppingSeveral() async throws {
        let fixture = try await ConnectionsFixture()
        let group = ConnectionGroup(name: "G")
        let (a, b, c) = (server("a", group: group.id), server("b", group: group.id), server("c", group: group.id))
        let (d, e) = (server("d"), server("e"))
        try await save([a, b, c, d, e], groups: [group], in: fixture)
        let actions = ConnectionListActions(model: fixture.model)

        // Before the first row that is not dragged itself.
        await actions.drop([e, a, d].map(\.id.uuidString), into: group.id, before: 0)
        #expect(fixture.list.contents.connections(in: group.id).map(\.name) == ["e", "a", "d", "b", "c"])
        #expect(fixture.list.contents.connections(in: nil).isEmpty)
    }

    @Test("An import names every field that is not valid as the editor does")
    func reasons() {
        for field in ConnectionField.allCases where field != .options && field != .share {
            #expect(ConnectionEditorField(rawValue: field.rawValue) != nil, "\(field)")
        }
        let texts = ConnectionField.allCases.map { ConnectionListTexts.reason(.invalid($0)) }
        #expect(Set(texts).count == texts.count)
    }

    @Test("The SSH aliases are read once for the window, not for each selected connection")
    func aliases() async throws {
        let fixture = try await ConnectionsFixture()
        let (first, second) = (server("one"), server("two"))
        try await save([first, second], in: fixture)
        func reads() -> Int { fixture.engine.requests.count { $0 == .listSSHConfigHosts } }
        let panel = screen(ConnectionsWindow(windows: fixture.windows))
        try await wait("The aliases") { reads() == 1 }
        for spec in [first, second] {
            fixture.list.selection = [spec.id]
            try await wait("The editor") { fixture.model.editor?.draft.id == spec.id }
            panel.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(reads() == 1)
    }

    @Test("Import of a file that is no export says why, and every failure has a text")
    func failures() async throws {
        let failures: [ConnectionImportChoice.Failure] = [
            .tooLarge, .notAnExport, .newerVersion, .unreadable, .hostsUnavailable, .noHosts,
        ]
        let texts = failures.map(ConnectionListTexts.failure)
        #expect(Set(texts).count == failures.count)
        #expect(!texts.contains { $0.hasPrefix("connections.") })
        #expect(
            ConnectionListTexts.failure(.hostsUnavailable)
                == "The background service did not answer, so the hosts of ~/.ssh/config could not be read.")
        #expect(ConnectionListTexts.failure(.noHosts) == "No hosts were found in ~/.ssh/config.")

        let fixture = try await ConnectionsFixture()
        fixture.engine.answer = { _ in throw VFSError.connectionLost }
        let actions = ConnectionListActions(model: fixture.model)
        await actions.importSSHHosts()
        #expect(actions.problem == ConnectionListTexts.failure(.hostsUnavailable))
        #expect(actions.importing == nil)
        actions.problem = nil
        fixture.engine.answer = { _ in .sshConfigHosts([]) }
        await actions.importSSHHosts()
        #expect(actions.problem == ConnectionListTexts.failure(.noHosts))
        #expect(actions.importing == nil)
        actions.problem = nil
        await actions.importFile(fixture.folder.appendingPathComponent("absent.cfmconnections"))
        #expect(actions.problem == ConnectionListTexts.failure(.unreadable))
    }

    @Test("The import sheet lists what was found and what was skipped, and adds only the ticked connections")
    func importSheet() async throws {
        let fixture = try await ConnectionsFixture()
        var kept = server("kept")
        kept.isFavourite = true
        kept.localFolder = "/tmp"
        let left = server("left")
        var file = try #require(
            String(data: try ConnectionExport.data(connections: [kept, left], groups: []), encoding: .utf8))
        file = file.replacingOccurrences(
            of: "\"connections\" : [", with: "\"connections\" : [ {\"name\":\"odd\",\"protocol\":\"gopher\"},")
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let url = fixture.folder.appendingPathComponent("in.cfmconnections")
        try Data(file.utf8).write(to: url)

        let actions = ConnectionListActions(model: fixture.model)
        await actions.importFile(url)
        let choice = try #require(actions.importing)
        #expect(choice.skipped.map(\.reason) == [.unknownProtocol])

        var added: ConnectionImportChoice?
        let panel = screen(ConnectionImportSheet(choice: choice, add: { added = $0 }, cancel: {}))
        let texts = panel.elements.texts
        for text in ["kept", "left", "odd", "Unknown protocol", "Favourite", "Local Folder", "/tmp"] {
            #expect(texts.contains { $0.contains(text) }, "\(text)")
        }
        // SwiftUI draws its check boxes itself, without an AppKit control.
        let boxes = panel.elements.filter { $0.role == .checkBox }
        try #require(boxes.count == 2)
        boxes[1].press()
        panel.pressReturn()
        try await wait("Import") { added != nil }
        await actions.add(try #require(added))
        #expect(try await fixture.stored().map(\.name) == ["kept"])
        #expect(actions.importing == nil)
    }

    @Test("Export has the selected connections, or all of them when none is selected")
    func export() async throws {
        let fixture = try await ConnectionsFixture()
        let (first, second) = (server("one"), server("two"))
        try await save([first, second], in: fixture)
        let actions = ConnectionListActions(model: fixture.model)

        await actions.export([first.id])
        var data = try #require(actions.exporting).data
        #expect(try ConnectionImport(exportedData: data).connections.map(\.name) == ["one"])
        await actions.export([])
        data = try #require(actions.exporting).data
        #expect(try ConnectionImport(exportedData: data).connections.map(\.name) == ["one", "two"])
    }

    @Test("Closing the window cancels the test")
    func closing() async throws {
        let fixture = try await ConnectionsFixture()
        let panel = screen(ConnectionsWindow(windows: fixture.windows))
        fixture.model.add(.sftp)
        try await wait("The editor") { fixture.model.editor != nil }
        let editor = try #require(fixture.model.editor)
        editor.type("example.org", in: .host)
        fixture.model.startTest()
        #expect(fixture.model.test.state == .testing)
        panel.close()
        try await wait("The test cancelled") { fixture.model.test.state == .idle }
    }

    @Test("Every key that the window uses is in the String Catalog")
    func keys() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("../../Sources/AppUI").standardized
        let catalog = try #require(
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: root.appendingPathComponent("Resources/Localizable.xcstrings")))
                as? [String: Any])
        let keys = Set(try #require(catalog["strings"] as? [String: Any]).keys.map { String($0.prefix { $0 != " " }) })
        let files = [
            "Connections/ConnectionsWindow", "Connections/ConnectionListView", "Connections/ConnectionRow",
            "Connections/ConnectionImportSheet", "Connections/ConnectionListTexts", "CleanerApp",
        ]
        var used: Set<String> = []
        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent("\(file).swift"), encoding: .utf8)
            for match in source.matches(of: /"(connections\.[A-Za-z][A-Za-z.]*)["\ ]/) {
                used.insert(String(match.1))
            }
        }
        // The identifier of the scene is not a key.
        used.remove("connections.window")
        #expect(used.count > 20)
        #expect(used.subtracting(keys) == [])
    }
}
