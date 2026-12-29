import Foundation
import UniformTypeIdentifiers
import VFS

extension Entry {
    /// A directory that is shown as a folder: packages count as files (local-files.md section 3).
    package var isFolder: Bool { kind == .directory && !isPackage }
}

/// The system's localised type description of an entry, for the Kind column and for sorting by it. Asks the system once
/// per file name extension.
public struct KindText: Sendable {
    private struct Kind: Sendable {
        let type: UTType
        let text: String
        let key: NameKey
    }

    private var kinds: [String: Kind] = [:]

    public init() {}

    public mutating func type(for entry: Entry) -> UTType { kind(of: entry).type }

    public mutating func text(for entry: Entry) -> String { kind(of: entry).text }

    mutating func key(for entry: Entry) -> NameKey { kind(of: entry).key }

    private mutating func kind(of entry: Entry) -> Kind {
        if entry.isFolder {
            return kind(cachedAs: "/folder", .folder)
        }
        if entry.kind == .symlink {
            return kind(cachedAs: "/symlink", .symbolicLink)
        }
        let pathExtension = (entry.name.display as NSString).pathExtension.lowercased()
        return kind(
            cachedAs: entry.isPackage ? "/package/" + pathExtension : pathExtension,
            UTType(filenameExtension: pathExtension, conformingTo: entry.isPackage ? .directory : .data))
    }

    /// "/" cannot be part of an extension, so the names above that begin with it do not collide with one.
    private mutating func kind(cachedAs name: String, _ type: @autoclosure () -> UTType?) -> Kind {
        if let kind = kinds[name] {
            return kind
        }
        let type = type() ?? .data
        // A type that the system does not know has no description of its own.
        let text = type.localizedDescription ?? UTType.data.localizedDescription ?? ""
        let kind = Kind(type: type, text: text, key: NameKey(text))
        kinds[name] = kind
        return kind
    }
}
