#if canImport(Darwin)
    import CoreServices
    import Darwin
    import Foundation
    import VFS

    /// Marks the opened file as downloaded, as a browser does (security.md section 4.4). Foundation has no call for a
    /// descriptor, so the file is named as `setTags` does it. An error means that the file must not be used.
    func setQuarantine(_ descriptor: Int32, _ path: VFSPath) throws {
        var status = stat()
        try check(fstat(descriptor, &status), path)
        if try isNamedByNumbers(descriptor, path) {
            return try writeQuarantine(to: URL(filePath: "/.vol/\(status.st_dev)/\(status.st_ino)"), of: path)
        }
        let current = try vfsPath(currentFilePath(descriptor, path))
        // Before, and after: a part of the path can be replaced meanwhile, and then another file is marked.
        guard let url = fileURL(current), leads(current, to: descriptor) else { throw VFSError.notFound(path) }
        try writeQuarantine(to: url, of: path)
        guard leads(current, to: descriptor) else { throw VFSError.notFound(path) }
    }

    private func leads(_ path: VFSPath, to descriptor: Int32) -> Bool {
        var (found, status) = (stat(), stat())
        return fstat(descriptor, &status) == 0 && withFilePath(path, { lstat($0, &found) }) == 0
            && isSameItem(found, status)
    }

    private func writeQuarantine(to url: URL, of path: VFSPath) throws {
        var url = url
        var values = URLResourceValues()
        // The name of the app, because by itself the system takes that of the engine.
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "CleanerFiles",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        do {
            try url.setResourceValues(values)
        } catch {
            throw vfsError(error as NSError, path)
        }
    }
#endif
