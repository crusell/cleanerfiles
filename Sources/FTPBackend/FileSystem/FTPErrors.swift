import VFS

/// What a `550` or `553` means by its text (protocols.md section 6.5).
enum RefusalMeaning {
    case notFound, permissionDenied, alreadyExists, directoryNotEmpty, isADirectory, notADirectory, nameInvalid

    /// nil if the text does not tell. `path` can be in the text, and must not count.
    init?(code: Int, text: String, path: String) {
        let text = (path.count > 1 ? text.replacing(path, with: "") : text).lowercased()
        func says(_ parts: String...) -> Bool { parts.contains { text.contains($0) } }
        if says("no such file", "not found", "does not exist") {
            self = .notFound
        } else if says("permission", "access is denied") {
            self = .permissionDenied
        } else if says("not empty") {
            self = .directoryNotEmpty
        } else if says("is a directory", "not a plain file", "not a regular file") {
            self = .isADirectory
        } else if says("not a directory") {
            self = .notADirectory
        } else if says("exists") {
            self = .alreadyExists
        } else if code == 553, says("name") {
            self = .nameInvalid
        } else {
            return nil
        }
    }

    func error(at path: VFSPath) -> VFSError {
        switch self {
        case .notFound: .notFound(path)
        case .permissionDenied: .permissionDenied(path)
        case .alreadyExists: .alreadyExists(path)
        case .directoryNotEmpty: .directoryNotEmpty(path)
        case .isADirectory: .isADirectory(path)
        case .notADirectory: .notADirectory(path)
        case .nameInvalid: .nameInvalid(path.components.last?.display ?? "")
        }
    }
}

extension VFSError {
    /// Of a refusal that says nothing without the path. nil for every other error.
    var ftpRefusal: (code: Int, text: String)? {
        guard case .other("ftp", let code, let text) = self, code == 550 || code == 553 else { return nil }
        return (code, text)
    }
}
