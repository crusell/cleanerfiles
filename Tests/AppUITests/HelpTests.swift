import AppKit
import ConnectionStore
import Credentials
import SwiftUI
import TerminalUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_Help {
    private let topics = HelpTopic.adding(.cleaner, to: HelpTopic.pages())

    private func topic(_ markdown: String) throws -> HelpTopic {
        try HelpTopic(id: "x", markdown: markdown)
    }

    // MARK: - The pages

    @Test("Every page has a title, some text and only the Markdown that the window can show")
    func pages() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/AppUI/Resources/Help/en-GB.lproj").standardizedFileURL
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".md") }
        #expect(HelpTopic.files.map(\.lastPathComponent) == names.sorted())
        for file in HelpTopic.files {
            let topic = try HelpTopic(file: file)
            #expect(!topic.title.isEmpty && !topic.blocks.isEmpty, "\(file.lastPathComponent)")
        }
        #expect(
            topics.map(\.id) == [
                "two-panes", "browsing", "file-list", "column-view", "icon-view", "search-and-filter", "tabs",
                "quick-look", "inspector", "sidebar", "connect-to-a-server", "transfers", "connections",
                "file-commands", "edit-files-on-a-server",
                "existing-items", "passwords-and-host-keys", "synchronise-folders", "terminal", "hidden-files",
                "full-disk-access", "settings",
                "keyboard-shortcuts",
            ])
    }

    @Test("Every menu item that a page names is there under that name, and works")
    func menuItems() async throws {
        let root = Location(fileSystem: .local, path: .root)
        // Without a queue the commands of the transfers are not available yet.
        let transfers = TransferQueueModel(engine: FakeEngine().engine)
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)),
            transfers: transfers,
            // Without one the commands of the pasteboard are not available either.
            pasteboard: PasteboardModel(FakeFilePasteboard()))
        window.prepared = PreparedTransfersModel(transfers: transfers, store: nil)
        // Without connections the commands of the servers are not available yet.
        let directory = FileManager.default.temporaryDirectory.appending(path: "cfm-help-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try ConnectionLibrary(directory: directory)
        window.remote = RemoteConnections(
            coordinator: PromptCoordinator(
                prompts: PromptQueue(clock: ManualClock()), connections: ConnectionStates(),
                credentials: CredentialStore(keychain: InMemoryKeychain())),
            library: Task { library })
        window.folderSizes = FolderSizes(measureTree: transfers.measureTree)
        window.inspector = InspectorModel(window: window, services: .system, connections: nil)
        // Without one the commands of the sync windows are not available.
        window.onSync = { _ in }
        var paths: Set<String> = []
        window.terminals = TerminalSessionModel(remote: window.remote!) {
            TerminalEmulator(settings: SettingsModel(), pasteboard: .withUniqueName()) { _, _, _ in }
        }
        for menu in MenuBar.Menu.allCases {
            let menuTitle = MenuBar.title(for: "\(menu)")
            func add(_ command: Command, _ parents: [String]) {
                guard window.state(of: command) != .disabled(.notAvailableYet) else { return }
                paths.insert((parents + [command.title]).joined(separator: " › "))
            }
            // The system has these two items itself.
            if menu == .edit { for command in [Command.undo, .redo] { add(command, [menuTitle]) } }
            for item in MenuBar.groups(in: menu).joined() {
                switch item {
                case .command(let command): add(command, [menuTitle])
                case .submenu(let id, let commands):
                    let parents = [menuTitle, Command.title(for: id)]
                    // The app fills these itself.
                    if ["go.location", "server.connect", "server.runSyncPreset", "file.openWith"].contains(id)
                        || !commands.isEmpty
                    {
                        paths.insert(parents.joined(separator: " › "))
                    }
                    for command in commands { add(command, parents) }
                }
            }
        }
        // SwiftUI's own items, which the file views answer.
        for command in [Command.cut, .copy, .paste, .selectAll] {
            #expect(window.state(of: command) != .disabled(.notAvailableYet))
            paths.insert([MenuBar.title(for: "edit"), command.title].joined(separator: " › "))
        }
        var named: Set<String> = []
        var ofTransfers: Set<String> = []
        var ofFileCommands: Set<String> = []
        var ofConnecting: Set<String> = []
        var count = 0
        for topic in topics {
            for block in topic.blocks {
                let text: AttributedString
                switch block {
                case .heading(let part), .paragraph(let part), .item(_, let part): text = part
                case .shortcut: continue
                }
                for run in text.runs where run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                    let name = String(text[run.range].characters)
                    guard name.contains("›") else { continue }
                    count += 1
                    if topic.id == "search-and-filter" { named.insert(name) }
                    if topic.id == "transfers" { ofTransfers.insert(name) }
                    if topic.id == "file-commands" { ofFileCommands.insert(name) }
                    if topic.id == "connect-to-a-server" { ofConnecting.insert(name) }
                    #expect(paths.contains(name), "\(topic.id)")
                }
            }
        }
        #expect(count > 20)
        #expect(!paths.contains("Server › Connect to a Server…"), "A path that does not exist is still refused")
        #expect(
            ofConnecting.isSuperset(of: [
                "Server › Connect to Server…", "Server › Disconnect", "Server › Reconnect",
                "Server › Favourite Servers",
            ]))
        #expect(named == ["Edit › Find", "Edit › Filter in Pane", "View › Show Hidden Files"])
        #expect(
            ofTransfers.isSuperset(of: [
                "File › Copy to Other Pane", "File › Prepare Copy to Other Pane", "File › Prepare Move to Other Pane",
                "Server › Start Prepared Transfers",
            ]))
        #expect(
            ofFileCommands.isSuperset(of: [
                "File › Copy to Other Pane", "File › Move to Other Pane", "File › Rename", "File › Duplicate",
                "File › New Folder", "File › New File", "File › Move to Trash", "File › Delete Immediately…",
                "Edit › Cut", "Edit › Copy", "Edit › Paste", "Edit › Move Item Here", "Edit › Copy Path",
                "Edit › Undo", "Edit › Redo",
            ]))
    }

    // MARK: - Markdown

    @Test("Headings, paragraphs and lists become blocks, and inline styles stay")
    func blocks() throws {
        let topic = try topic("# Title\n\nSome *text*\nhere.\n\n## Part\n\n- one\n- two\n\n1. first\n2. second\n")
        #expect(topic.title == "Title")
        #expect(topic.blocks.map(\.text) == ["Some text here.", "Part", "one", "two", "first", "second"])
        let numbers = topic.blocks.map { if case .item(let number, _) = $0 { number } else { -1 } }
        #expect(numbers == [-1, -1, nil, nil, 1, 2])
        guard case .paragraph(let text) = topic.blocks[0], case .heading = topic.blocks[1] else {
            Issue.record("\(topic.blocks)")
            return
        }
        #expect(text.runs.contains { $0.inlinePresentationIntent == .emphasized })
    }

    @Test(
        "Other Markdown is refused",
        arguments: [
            "> quote", "```\ncode\n```", "---", "[link](https://example.com)", "![image](x.png)", "<b>html</b>",
            "- a\n  - nested", "### Level 3", "# Second title", "| a | b |\n|---|---|\n| c | d |", "~~gone~~",
        ])
    func unsupported(markdown: String) {
        #expect(throws: HelpTopic.MarkdownError.self) { try topic("# Title\n\n\(markdown)\n") }
    }

    @Test("A page without a title is refused")
    func noTitle() {
        #expect(throws: HelpTopic.MarkdownError.noTitle) { try topic("Text") }
    }

    // MARK: - Search

    @Test("The search finds a topic by words of its text, case and diacritics aside")
    func search() throws {
        let help = HelpModel { [topics] in topics }
        #expect(help.results == topics)
        help.query = "network VOLUMES"
        #expect(help.results.map(\.id) == ["browsing"])
        #expect(help.topic?.id == "browsing", "The topic that is shown is one of the results")
        help.query = "switch pane"
        #expect(help.results.map(\.id) == ["two-panes", "keyboard-shortcuts"])
        help.query = "xyzzy"
        #expect(help.results.isEmpty)
        #expect(help.topic != nil)
        help.query = " "
        #expect(help.results == topics)
    }

    @Test("Showing a topic ends the search")
    func show() {
        let help = HelpModel { [topics] in topics }
        help.show()
        #expect(help.selection == "two-panes")
        help.query = "network volumes"
        help.show(HelpTopic.keyboardShortcuts)
        #expect(help.query.isEmpty)
        #expect(help.topic?.id == "keyboard-shortcuts")
        help.show()
        #expect(help.topic?.id == "two-panes")
    }

    @Test("The topic stays when the list has no selection")
    func clearedSelection() {
        let help = HelpModel { [topics] in topics }
        help.show("sidebar")
        help.selection = nil
        #expect(help.selection == "sidebar")
        #expect(help.topic?.id == "sidebar")
    }

    // MARK: - Keyboard shortcuts

    private func rows(_ blocks: [HelpTopic.Block]) -> [String: [String]] {
        blocks.reduce(into: [:]) {
            if case .shortcut(let command, let keys) = $1 { $0[command] = keys }
        }
    }

    @Test("The Keyboard Shortcuts topic has every command of the table once, with all its keys")
    func shortcuts() throws {
        let topic = try #require(topics.first { $0.id == HelpTopic.keyboardShortcuts })
        let rows = rows(topic.blocks)
        let count = topic.blocks.count { if case .shortcut = $0 { true } else { false } }
        #expect(count == KeyBindingTable.cleaner.bindings.count)
        for (command, chords) in KeyBindingTable.cleaner.bindings {
            #expect(command.title != "command.\(command.id)", "It has a name")
            #expect(rows[command.title] == chords.map(\.symbols))
        }
        #expect(rows["New Folder"] == ["⇧⌘N", "F7"])
        #expect(rows["Quick Look"] == ["Space", "⌘Y", "F3"])
        let headings = topic.blocks.compactMap {
            if case .heading(let text) = $0 { String(text.characters) } else { nil }
        }
        #expect(
            headings == ["CleanerFiles", "File", "Edit", "View", "Go", "Server", "Window", "In a Pane"])
    }

    @Test("A changed shortcut shows with its new keys")
    func changedShortcut() {
        let changed = KeyBindingTable([.reload: [KeyChord([.control, .option], .function(12))], .share: []])
        #expect(rows(HelpTopic.shortcuts(changed)) == ["Reload": ["⌃⌥F12"]])
    }
}
