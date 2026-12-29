import Foundation
import VFS

extension FileName {
    /// The name of a row that stands for an item anywhere on the Mac. Its bytes are the absolute path, so that two items
    /// of one name are two rows and no folder accepts it as a name; it is shown as the last component.
    package init(resultAt path: VFSPath) {
        var raw = Data()
        for component in path.components {
            raw.append(UInt8(ascii: "/"))
            raw.append(component.raw)
        }
        if raw.isEmpty {
            raw.append(UInt8(ascii: "/"))
        }
        self.init(raw: raw, display: path.name)
    }

    /// The path of such a row; nil for the name of an item in a folder.
    package var resultPath: VFSPath? {
        guard raw.first == UInt8(ascii: "/") else { return nil }
        return try? VFSPath(components: raw.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
    }
}

extension Entry {
    /// The same item as a row of a search.
    package func result(at path: VFSPath) -> Entry {
        Entry(
            name: FileName(resultAt: path), kind: kind, size: size, modified: modified, created: created,
            permissions: permissions, symlinkTarget: symlinkTarget, isHidden: isHidden,
            backendSpecific: backendSpecific)
    }
}
