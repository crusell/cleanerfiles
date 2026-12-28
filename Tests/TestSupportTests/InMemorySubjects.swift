import Foundation
import VFS

@testable import TestSupport

/// One conformance subject per column of the capabilities matrix (`protocols.md` section 10), and three variants.
enum InMemorySubjects {
    static let all = [sftp, sftpNoExtensions, scp, ftp, ftpNoExtensions, s3, webDAV, archive, localLike]

    static let sftp = subject("sftp", sftpCapabilities)

    static let sftpNoExtensions = subject(
        "sftpNoExtensions",
        changing(sftpCapabilities) {
            $0.atomicRename = false
            $0.copyWithinFileSystem = false
            $0.freeSpace = false
        })

    static let scp = subject(
        "scp",
        Capabilities(
            caseSensitive: true, resumeRead: false, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true, trash: false,
            freeSpace: true, maxConcurrentOperations: 1, readOnly: false, limited: true))

    static let ftp = subject("ftp", ftpCapabilities, precision: .minute)

    /// A `Windows_NT` server without `REST`, `MFMT` and `HASH`.
    static let ftpNoExtensions = subject(
        "ftpNoExtensions",
        changing(ftpCapabilities) {
            $0.caseSensitive = false
            $0.resumeRead = false
            $0.checksums = []
            $0.setModifiedOnWrite = false
            $0.setModified = false
            $0.posixPermissions = false
        }, precision: .minute)

    static let s3 = subject(
        "s3",
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: false,
            sinkPublishesAtomically: true, bulkRemove: true, copyWithinFileSystem: true, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
            freeSpace: false, maxConcurrentOperations: 4, readOnly: false, limited: false))

    /// With the Nextcloud profile.
    static let webDAV = subject(
        "webDAV",
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: true, checksums: [],
            setModifiedOnWrite: true, setModified: false, posixPermissions: false, symlinks: false, trash: false,
            freeSpace: true, maxConcurrentOperations: 4, readOnly: false, limited: false))

    static let archive = subject(
        "archive",
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: true, trash: false,
            freeSpace: false, maxConcurrentOperations: 1, readOnly: true, limited: false),
        id: .archive(container: Location(fileSystem: .local, path: .root)))

    /// The values of `local-files.md` section 12 for a volume that ignores case.
    static let localLike = subject(
        "localLike",
        Capabilities(
            caseSensitive: false, resumeRead: true, resumeWrite: true, atomicRename: true,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: true,
            checksums: [.crc32, .crc32c, .md5, .sha1, .sha256],
            setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true, trash: true,
            freeSpace: true, maxConcurrentOperations: 8, readOnly: false, limited: false),
        id: .local, precision: .nanosecond)

    /// The checks that have nothing to check, by subject name.
    static let expectedSkips: [String: Set<String>] = [
        "sftp": ["C34", "C45", "C46"],
        "sftpNoExtensions": ["C34", "C45", "C46"],
        "scp": ["C34", "C45", "C46"],
        "localLike": ["C34", "C45", "C46"],
        "ftp": ["C09", "C25", "C34", "C45", "C46"],
        "ftpNoExtensions": ["C09", "C25", "C34", "C45", "C46"],
        "webDAV": ["C09", "C25", "C34", "C45", "C46"],
        "s3": ["C09", "C25", "C34", "C46"],
        "archive": Set((Array(15...30) + [33, 36, 37] + Array(40...46)).map { "C\($0)" }),
    ]

    /// The same subject with its connected file system wrapped.
    static func wrapping(
        _ subject: ConformanceSubject, _ wrap: @escaping @Sendable (any FileSystem) -> any FileSystem
    ) -> ConformanceSubject {
        var result = subject
        result.connect = { wrap(try await subject.connect()) }
        return result
    }

    /// A subject with a stored tree of its own, for tests that may damage it. Its seed directory holds `nodes`, by
    /// default the seed tree without the 5,000 files and the 8 MiB file: enough for a check that reads neither.
    static func fresh(
        name: String, capabilities: Capabilities, nodes: [TreeNode]? = nil
    ) async throws -> ConformanceSubject {
        let small = SeedTree.nodes(symlinks: capabilities.symlinks).filter {
            $0.name.display != SeedTree.manyDirectory && $0.name != SeedTree.largeFile.name
        }
        let result = subject(name, capabilities, nodes: nodes ?? small)
        _ = try await result.connect()
        return result
    }

    // MARK: - Building

    private static let sftpCapabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: true, sinkPublishesAtomically: false,
        bulkRemove: false, copyWithinFileSystem: true, checksums: [], setModifiedOnWrite: true, setModified: true,
        posixPermissions: true, symlinks: true, trash: false, freeSpace: true, maxConcurrentOperations: 8,
        readOnly: false, limited: false)

    private static let ftpCapabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: false, sinkPublishesAtomically: false,
        bulkRemove: false, copyWithinFileSystem: false, checksums: [.crc32, .md5, .sha1, .sha256],
        setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: false, trash: false,
        freeSpace: false, maxConcurrentOperations: 1, readOnly: false, limited: false)

    private static func changing(_ capabilities: Capabilities, _ change: (inout Capabilities) -> Void) -> Capabilities {
        var result = capabilities
        change(&result)
        return result
    }

    private static func path(_ names: String...) -> VFSPath {
        // The names are constants of this file and valid.
        try! VFSPath(components: names.map { FileName(raw: Data($0.utf8)) })
    }

    /// The tree is built once, when the subject is made; every `connect` then waits for it and shares it.
    private static func subject(
        _ name: String, _ capabilities: Capabilities, id: FileSystemID = .connection(UUID()),
        precision: Timestamp.Precision = .second, nodes: [TreeNode]? = nil
    ) -> ConformanceSubject {
        let partSize = 64 * 1024
        let deniedFile = path("denied", "file")
        let deniedDirectory = path("denied", "directory")
        let built = Task {
            let fileSystem = InMemoryFileSystem(
                id: id, capabilities: capabilities, timestampPrecision: precision, partSize: partSize)
            let writer = fileSystem.view(capabilities: changing(capabilities) { $0.readOnly = false })
            for directory in [path("scratch"), path("seed"), path("denied"), deniedDirectory] {
                try await writer.createDirectory(directory)
            }
            try await TreeBuilder.build(
                nodes ?? SeedTree.nodes(symlinks: capabilities.symlinks), in: path("seed"), on: writer)
            try await writer.writeFile(deniedFile, Data("denied".utf8))
            await writer.deny(deniedFile)
            await writer.deny(deniedDirectory)
            return fileSystem
        }
        return ConformanceSubject(
            name: name, id: id, scratch: path("scratch"), seed: path("seed"),
            deniedFile: deniedFile, deniedDirectory: deniedDirectory, partSize: partSize,
            connect: { try await built.value })
    }
}
