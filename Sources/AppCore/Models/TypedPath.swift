import Foundation
import VFS

extension VFSPath {
    /// The name of the folder, "/" for the root.
    public var name: String { components.last?.display ?? "/" }

    /// What the Go to Folder field shows: "/" and the display names.
    public var typed: String {
        "/" + components.map(\.display).joined(separator: "/")
    }
}

/// The text of the Go to Folder field, taken apart. The names are still text.
package struct TypedPath: Equatable, Sendable {
    package enum Start: Sendable { case root, home, folder }

    package let start: Start
    package let ascents: Int  // folders to go up from `start` before `names` apply
    package let names: [String]

    /// "~" and "~/…" start at the home folder, "/" at the root, anything else at the current folder. ".", ".." and
    /// repeated slashes are resolved in the text. nil for an empty text.
    package init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var parts = text.split(separator: "/")[...]
        if text.hasPrefix("/") {
            start = .root
        } else if parts.first == "~" {
            start = .home
            parts = parts.dropFirst()
        } else {
            start = .folder
        }
        var ascents = 0
        var names: [String] = []
        for part in parts {
            switch part {
            case ".": break
            case "..":
                if names.popLast() == nil { ascents += 1 }
            default: names.append(String(part))
            }
        }
        self.ascents = ascents
        self.names = names
    }
}
