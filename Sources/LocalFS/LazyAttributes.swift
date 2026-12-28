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

    private func vfsError(_ error: NSError, _ path: VFSPath) -> VFSError {
        for error in [error] + error.underlyingErrors.map({ $0 as NSError }) where error.domain == NSPOSIXErrorDomain {
            return posixError(Int32(truncatingIfNeeded: error.code), path)
        }
        // Not the text of the error, which is localised and has the name of the file in it.
        return .other(domain: error.domain, code: error.code, message: "resource values")
    }

    /// Whether Finder shows the directory as one file.
    func isPackage(_ directory: VFSPath) -> Bool {
        (try? fileURL(directory)?.resourceValues(forKeys: [.isPackageKey]))?.isPackage ?? false
    }

    /// Made by Core Foundation, which keeps bytes that are not UTF-8; `URL` itself would replace them, and so name
    /// another item.
    func fileURL(_ path: VFSPath) -> URL? {
        withFilePath(path) { path in
            let count = strlen(path)
            return path.withMemoryRebound(to: UInt8.self, capacity: count) {
                CFURLCreateFromFileSystemRepresentation(nil, $0, count, false) as URL?
            }
        }
    }

    /// The path without symlinks and in the letter case that is stored, or as given when it cannot be resolved.
    func resolved(_ path: VFSPath) -> VFSPath {
        guard let resolved = withFilePath(path, { realpath($0, nil) }) else { return path }
        defer { free(resolved) }
        let names = Data(bytes: resolved, count: strlen(resolved)).split(separator: UInt8(ascii: "/"))
        return (try? VFSPath(components: names.map { FileName(raw: Data($0)) })) ?? path
    }
#endif
