import Foundation
import VFS

extension VFSPath {
    /// Throws `VFSError.nameInvalid` as `init(components:)` does.
    package func appending(_ name: FileName) throws -> VFSPath {
        try VFSPath(components: components + [name])
    }

    /// The name's bytes are its UTF-8.
    package func appending(_ name: String) throws -> VFSPath {
        try appending(FileName(raw: Data(name.utf8)))
    }

    /// `nil` for the root.
    package var parent: VFSPath? {
        // A prefix of valid components is valid, so this cannot fail.
        components.isEmpty ? nil : try? VFSPath(components: components.dropLast())
    }
}
