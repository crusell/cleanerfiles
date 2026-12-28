import Foundation
import UniformTypeIdentifiers
import VFS

extension Entry {
    /// A directory that is shown as a folder: packages count as files (local-files.md section 3).
    var isFolder: Bool { kind == .directory && !isPackage }

    var isPackage: Bool { kind == .directory && backendSpecific["isPackage"] == "1" }
}

/// The system's localised type description of an entry, prepared for sorting. One value serves one sort: it asks the
/// system once per file name extension.
struct KindText {
    private var keys: [String: NameKey] = [:]

    mutating func key(for entry: Entry) -> NameKey {
        // "/" cannot be part of an extension, so these cache keys do not collide with one.
        let cached: String
        if entry.isFolder {
            cached = "/folder"
        } else if entry.kind == .symlink {
            cached = "/symlink"
        } else {
            let pathExtension = (entry.name.display as NSString).pathExtension.lowercased()
            cached = entry.isPackage ? "/package/" + pathExtension : pathExtension
        }
        if let key = keys[cached] {
            return key
        }
        let key = NameKey(Self.text(for: entry))
        keys[cached] = key
        return key
    }

    private static func text(for entry: Entry) -> String {
        let type: UTType?
        if entry.isFolder {
            type = .folder
        } else if entry.kind == .symlink {
            type = .symbolicLink
        } else {
            type = UTType(
                filenameExtension: (entry.name.display as NSString).pathExtension,
                conformingTo: entry.isPackage ? .directory : .data)
        }
        return type?.localizedDescription ?? UTType.data.localizedDescription ?? ""
    }
}
