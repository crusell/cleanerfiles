import Foundation
import UniformTypeIdentifiers
import VFS

extension Entry {
    /// A directory that is shown as a folder: packages count as files (local-files.md section 3).
    var isFolder: Bool { kind == .directory && !isPackage }
}

/// The system's localised type description of an entry, prepared for sorting. One value serves one sort: it asks the
/// system once per file name extension.
struct KindText {
    private var keys: [String: NameKey] = [:]

    mutating func key(for entry: Entry) -> NameKey {
        if entry.isFolder {
            return key(cachedAs: "/folder", .folder)
        }
        if entry.kind == .symlink {
            return key(cachedAs: "/symlink", .symbolicLink)
        }
        let pathExtension = (entry.name.display as NSString).pathExtension.lowercased()
        return key(
            cachedAs: entry.isPackage ? "/package/" + pathExtension : pathExtension,
            UTType(filenameExtension: pathExtension, conformingTo: entry.isPackage ? .directory : .data))
    }

    /// "/" cannot be part of an extension, so the names above that begin with it do not collide with one.
    private mutating func key(cachedAs name: String, _ type: @autoclosure () -> UTType?) -> NameKey {
        if let key = keys[name] {
            return key
        }
        let key = NameKey(type()?.localizedDescription ?? UTType.data.localizedDescription ?? "")
        keys[name] = key
        return key
    }
}
