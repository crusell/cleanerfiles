import AppKit
import InMemoryFS
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_MenuItems {
    private let window: WindowModel

    init() {
        let root = Location(fileSystem: .local, path: .root)
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)))
    }

    /// The menu as AppKit gets it from SwiftUI.
    private func items(_ menu: MenuBar.Menu, of window: WindowModel?) -> [NSMenuItem] {
        let hosting = NSHostingMenu(
            rootView: MenuItems(menu: menu, window: window, settings: window?.settings ?? SettingsModel()) { [window] in
                window?.perform($0)
            })
        hosting.update()
        return hosting.items.filter { !$0.isSeparatorItem }
    }

    @Test(
        "Every item has a title from the String Catalog and the first key of its command",
        arguments: MenuBar.Menu.allCases)
    func titlesAndKeys(menu: MenuBar.Menu) throws {
        let expected = MenuBar.groups(in: menu).joined()
        let items = items(menu, of: window)
        try #require(items.count == expected.count)
        for (item, expected) in zip(items, expected) {
            switch expected {
            case .command(let command):
                try expect(item, command)
            case .submenu(let id, let commands):
                #expect(item.title == Command.title(for: id))
                #expect(item.title != "command.\(id)")
                let children = item.submenu?.items ?? []
                try #require(children.count == commands.count, "\(id)")
                for (child, command) in zip(children, commands) { try expect(child, command) }
            }
        }
    }

    @Test("Recent Folders has the names of the folders, or cannot be opened when there are none")
    func recentFolders() throws {
        let title = Command.title(for: "go.location")
        let empty = try #require(items(.go, of: window).first { $0.title == title })
        #expect(empty.submenu == nil)
        #expect(!empty.isEnabled)
        for folder in ["one", "two"] {
            window.recentFolders.add(Location(fileSystem: .local, path: try VFSPath.root.appending(folder)))
        }
        let item = try #require(items(.go, of: window).first { $0.title == title })
        #expect(item.submenu?.items.map(\.title) == ["two", "one"])
        #expect(item.submenu?.items.map(\.toolTip) == ["/two", "/one"])
    }

    @Test(
        "The File menu says Move to Trash where there is a Trash or nothing is known, and Delete… where there is none",
        arguments: [(Bool?.none, "Move to Trash"), (true, "Move to Trash"), (false, "Delete…")])
    func trashOrDelete(trash: Bool?, title: String) throws {
        window.pane(window.activePane).currentTab.capabilities = trash.map {
            var capabilities = Capabilities.inMemoryDefault
            capabilities.trash = $0
            return capabilities
        }
        let titles = items(.file, of: window).map(\.title)
        #expect(titles.contains(title))
        #expect(titles.contains("Move to Trash") != titles.contains("Delete…"))
        #expect(titles.contains("Delete Immediately…"))
    }

    @Test("For results, which the command puts into the Trash, the File menu says so")
    func trashOfResults() {
        let tab = window.pane(window.activePane).currentTab
        var capabilities = Capabilities.inMemoryDefault
        capabilities.trash = false
        tab.capabilities = capabilities
        tab.search(for: "a")
        #expect(tab.showsResults)
        #expect(items(.file, of: window).map(\.title).contains("Move to Trash"))
    }

    private func expect(_ item: NSMenuItem, _ command: Command) throws {
        #expect(item.title == command.title)
        #expect(item.title != "command.\(command.id)")
        #expect(item.isEnabled == window.menuState(of: command).isEnabled, "\(command)")
        #expect(item.state == (window.state(of: command).isChecked ? .on : .off), "\(command)")
        let chord = KeyBindingTable.cleaner.chords(for: command).first
        #expect(item.keyEquivalent.isEmpty == (chord == nil), "\(command)")
        guard let chord else { return }
        // AppKit moves a key that the keyboard layout cannot type, so only those that every layout has are compared.
        if case .character(let character) = chord.key, character.isLetter || character.isNumber {
            #expect(item.keyEquivalent == String(character))
        }
        if case .function(let number) = chord.key {
            #expect(item.keyEquivalent.unicodeScalars.first?.value == UInt32(NSF1FunctionKey + number - 1))
        }
        var modifiers = NSEvent.ModifierFlags()
        if chord.modifiers.contains(.control) { modifiers.insert(.control) }
        if chord.modifiers.contains(.option) { modifiers.insert(.option) }
        if chord.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if chord.modifiers.contains(.command) { modifiers.insert(.command) }
        #expect(item.keyEquivalentModifierMask == modifiers, "\(command)")
    }

    @Test("Choosing an item performs its command, and the menu then shows the new state")
    func choosing() async throws {
        // It delivers the action of a menu item.
        _ = NSApplication.shared
        let menu = NSHostingMenu(
            rootView: MenuItems(menu: .view, window: window, settings: window.settings) { [window] in window.perform($0)
            })
        menu.update()
        let index = try #require(menu.items.firstIndex { $0.title == Command.showHiddenFiles.title })
        #expect(menu.items[index].state == .off)
        menu.performActionForItem(at: index)
        #expect(window.showsHiddenFiles)
        // SwiftUI takes in a change in a later turn of the main actor.
        for _ in 0..<500 where menu.items[index].state == .off {
            try await Task.sleep(for: .milliseconds(10))
            menu.update()
        }
        #expect(menu.items[index].state == .on)
    }

    @Test(
        "Without a main window only Settings, New Window, the two that close a window, Connections and Help are enabled"
    )
    func noWindow() {
        let enabled = MenuBar.Menu.allCases.flatMap { items($0, of: nil) }.filter { $0.isEnabled && $0.submenu == nil }
        let expected = [Command.settings, .newWindow, .closeTab, .closeWindow, .connections, .help, .keyboardShortcuts]
        #expect(enabled.map(\.title) == expected.map(\.title))
    }

    @Test("Before a key that an item can have, the menus are brought in line with the app, also a submenu")
    func refresh() async throws {
        func event(_ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0)!
        }
        let (down, f5) = ("\u{F701}", "\u{F708}")
        for event in [event("\t"), event(" "), event("\r"), event(f5, .function), event("r", .command)] {
            #expect(event.canBeMenuKey)
        }
        #expect(event(down, [.function, .command]).canBeMenuKey)
        #expect(!event(down, [.function, .numericPad]).canBeMenuKey)
        #expect(event("\u{1B}", .shift).canBeMenuKey)
        #expect(!event("a").canBeMenuKey)
        #expect(!event("A", .shift).canBeMenuKey)

        let bar = NSMenu()
        let view = NSMenuItem()
        view.submenu = NSHostingMenu(
            rootView: MenuItems(menu: .view, window: window, settings: window.settings) { [window] in window.perform($0)
            })
        bar.addItem(view)
        bar.refresh()
        func single() -> NSMenuItem? {
            view.submenu?.items.compactMap(\.submenu).flatMap(\.items).first {
                $0.title == Command.setLayout(.single).title
            }
        }
        #expect(single()?.state == .off)
        window.layout = .single
        for _ in 0..<500 where single()?.state == .off {
            try await Task.sleep(for: .milliseconds(10))
            bar.refresh()
        }
        #expect(single()?.state == .on)
    }
}
