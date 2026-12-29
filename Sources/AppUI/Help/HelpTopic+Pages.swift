import AppCore
import Foundation

extension HelpTopic {
    /// The pages of the app's language, in the order of their file names. "20-browsing.md" has the identifier "browsing".
    static func pages(bindings: KeyBindingTable) -> [HelpTopic] {
        files.compactMap { file in
            // The tests read every page, so none is left out in the app.
            guard
                var topic = try? HelpTopic(
                    id: identifier(of: file), markdown: String(contentsOf: file, encoding: .utf8))
            else { return nil }
            if topic.id == keyboardShortcuts { topic.blocks += shortcuts(bindings) }
            return topic
        }
    }

    static var files: [URL] {
        (Bundle.module.urls(forResourcesWithExtension: "md", subdirectory: nil) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func identifier(of file: URL) -> String {
        String(file.deletingPathExtension().lastPathComponent.drop { $0.isNumber }.dropFirst())
    }

    /// Every command that has a shortcut, under the name of its menu and in the order of the menu. The commands that macOS
    /// adds to a menu come after ours.
    static func shortcuts(_ bindings: KeyBindingTable) -> [Block] {
        let inMenus = MenuBar.Menu.allCases.flatMap { MenuBar.groups(in: $0).joined() }.flatMap { item in
            switch item {
            case .command(let command): [command]
            case .submenu(_, let commands): commands
            }
        }
        let others = bindings.bindings.keys.filter { !inMenus.contains($0) }.sorted { $0.title < $1.title }
        let commands = (inMenus + others).filter { !bindings.chords(for: $0).isEmpty }
        return ["app", "file", "edit", "view", "go", "server", "window", "help", "context"].flatMap { menu in
            let rows = commands.filter { $0.id.hasPrefix(menu + ".") }.map {
                Block.shortcut(command: $0.title, keys: bindings.chords(for: $0).map(\.symbols))
            }
            let title = Bundle.module.localizedString(forKey: "menu.\(menu)", value: nil, table: nil)
            return rows.isEmpty ? [] : [.heading(AttributedString(title))] + rows
        }
    }
}
