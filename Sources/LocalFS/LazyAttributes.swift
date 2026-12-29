#if canImport(Darwin)
    import Darwin
    import Foundation
    import UniformTypeIdentifiers
    import VFS

    /// What a listing leaves out because it costs time per item (`local-files.md` section 2.1, tier 2). The caller
    /// asks for visible rows only and keeps the answers.
    public struct LazyAttributes: Equatable, Sendable {
        public let isAlias: Bool  // a Finder alias, never a symlink
        public let typeDescription: String?
        public let contentType: String?
        public let tags: [String]
        public let isUbiquitous: Bool
        public let downloadingStatus: String?
        public let allocatedSize: UInt64?
    }

    extension LocalFS {
        public func lazyAttributes(of path: VFSPath) async throws -> LazyAttributes {
            try await queue.run { try readLazyAttributes(path) }
        }
    }

    private func readLazyAttributes(_ path: VFSPath) throws -> LazyAttributes {
        var status = stat()
        try posixCall(path) { lstat($0, &status) }
        guard let url = fileURL(path) else { throw VFSError.nameInvalid(path.components.last?.display ?? "") }
        let values: URLResourceValues
        let cloud: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isAliasFileKey, .localizedTypeDescriptionKey, .contentTypeKey, .tagNamesKey,
                .totalFileAllocatedSizeKey,
            ])
            // Asked together with these, macOS 27.2 leaves out the tags.
            cloud = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        } catch {
            throw vfsError(error as NSError, path)
        }
        return LazyAttributes(
            isAlias: values.isAliasFile == true && status.st_mode & S_IFMT != S_IFLNK,
            typeDescription: values.localizedTypeDescription, contentType: values.contentType?.identifier,
            tags: values.tagNames ?? [], isUbiquitous: cloud.isUbiquitousItem ?? false,
            downloadingStatus: cloud.ubiquitousItemDownloadingStatus?.rawValue,
            allocatedSize: values.totalFileAllocatedSize.flatMap { UInt64(exactly: $0) })
    }

    /// The error of a call of Foundation, which `call` names. The two `OSStatus` codes are what writing tags gives for
    /// an item that may not be written and for one that is not there.
    func vfsError(_ error: NSError, _ path: VFSPath, _ call: String = "resource values") -> VFSError {
        for error in [error] + error.underlyingErrors.map({ $0 as NSError }) {
            switch (error.domain, error.code) {
            case (NSPOSIXErrorDomain, _): return posixError(Int32(truncatingIfNeeded: error.code), path)
            case (NSOSStatusErrorDomain, -5000): return .permissionDenied(path)  // afpAccessDenied
            case (NSOSStatusErrorDomain, -43): return .notFound(path)  // fnfErr
            default: continue
            }
        }
        // Not the text of the error, which is localised and has the name of the file in it.
        return .other(domain: error.domain, code: error.code, message: call)
    }

    /// Whether Finder shows the directory as one file.
    func isPackage(_ directory: VFSPath) -> Bool {
        (try? fileURL(directory)?.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }

    /// Made by Core Foundation, which keeps bytes that are not UTF-8; `URL` itself would replace them, and so name
    /// another item.
    package func fileURL(_ path: VFSPath) -> URL? {
        withFilePath(path) { path in
            let count = strlen(path)
            return path.withMemoryRebound(to: UInt8.self, capacity: count) {
                CFURLCreateFromFileSystemRepresentation(nil, $0, count, false) as URL?
            }
        }
    }
#endif
