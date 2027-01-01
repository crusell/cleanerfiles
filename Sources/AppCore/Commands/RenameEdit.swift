import Foundation
import VFS

/// The inline rename of one item (ui.md section 2.5). It names the item, so no refresh or other order can make it the
/// rename of another one.
public struct RenameEdit: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// Of the `TabModel`, because both panes can show one folder.
    package let tab: ObjectIdentifier
    /// `TabModel.visit`
    package let visit: Int
    public let folder: Location
    public let name: FileName
    public let isFolder: Bool
    /// Why the last name was refused. nil again while the next one is looked at.
    public internal(set) var problem: RenameProblem?
}

public enum RenameProblem: Hashable, Sendable {
    case empty, hasSlash, hasNull, exists
    /// The file system does not take it.
    case notAllowed
}

/// What a new item is called until the user renames it.
public struct NewItemNames: Equatable, Sendable {
    public var folder: String
    public var file: String

    public init(folder: String = "untitled folder", file: String = "untitled file") {
        self.folder = folder
        self.file = file
    }
}

/// Compares names as a file system does: never by their Unicode form, and by case only where that counts.
struct NameComparison {
    private let caseSensitive: Bool

    /// Unknown capabilities count as those of a file system that ignores case.
    init(_ capabilities: Capabilities?) {
        self.init(caseSensitive: capabilities?.caseSensitive == true)
    }

    init(caseSensitive: Bool) {
        self.caseSensitive = caseSensitive
    }

    /// Equal for names that cannot be in one folder together. Strings compare by canonical equivalence already.
    func key(_ name: String) -> String {
        if caseSensitive { return name }
        // Most names, and much faster.
        if name.utf8.allSatisfy({ $0 < 0x80 }) { return name.lowercased() }
        return name.folding(options: .caseInsensitive, locale: nil)
    }
}
