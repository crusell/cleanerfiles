import Foundation
import Synchronization
import VFS

/// Checks of names and of the operations that change the tree. A read-only file system runs C32 and C34 only.
extension Conformance {
    static let namespaceChecks: [ConformanceCheck] = [
        ConformanceCheck(id: "C23", behaviour: "createDirectory", body: c23),
        ConformanceCheck(id: "C24", behaviour: "remove", body: c24),
        ConformanceCheck(id: "C25", behaviour: "remove of a symlink", body: c25),
        ConformanceCheck(id: "C26", behaviour: "rename without overwrite", body: c26),
        ConformanceCheck(id: "C27", behaviour: "rename with overwrite", body: c27),
        ConformanceCheck(id: "C28", behaviour: "rename of a missing source or onto itself", body: c28),
        ConformanceCheck(id: "C29", behaviour: "setAttributes", body: c29),
        ConformanceCheck(id: "C30", behaviour: "copy, checksum, free space and trash", body: c30),
        ConformanceCheck(id: "C32", behaviour: "names round-trip by their bytes", runsReadOnly: true, body: c32),
        ConformanceCheck(id: "C33", behaviour: "case of names", body: c33),
        ConformanceCheck(id: "C34", behaviour: "a read-only file system", runsReadOnly: true, body: c34),
        ConformanceCheck(id: "C36", behaviour: "concurrent operations", body: c36),
        ConformanceCheck(id: "C40", behaviour: "invalid path components", body: c40),
        ConformanceCheck(id: "C41", behaviour: "makeName", body: c41),
        ConformanceCheck(id: "C42", behaviour: "createSymlink", body: c42),
        ConformanceCheck(id: "C43", behaviour: "removeMany", body: c43),
    ]

    // MARK: - Creating, removing and renaming

    @Sendable private static func c23(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let child = try directory.appending("child")
        try await fileSystem.createDirectory(child)
        let kind = try await fileSystem.stat(child, followSymlinks: false).kind
        try context.require(kind == .directory, "createDirectory made a \(kind)")

        try await context.expect("createDirectory on an existing directory", \.isAlreadyExists) {
            try await fileSystem.createDirectory(child)
        }
        let file = try directory.appending("file")
        try await fileSystem.writeSized(file, bytes(1, 10))
        try await context.expect("createDirectory on an existing file", \.isAlreadyExists) {
            try await fileSystem.createDirectory(file)
        }
        try await context.requireContent(file, bytes(1, 10))

        let missing = try directory.appending("missing")
        if context.subject.hasImpliedFolders {
            try await fileSystem.createDirectory(missing.appending("child"))
            let kind = try await fileSystem.stat(missing, followSymlinks: false).kind
            return try context.require(kind == .directory, "the implied folder is a \(kind)")
        }
        try await context.expect("createDirectory with a missing parent", \.isNotFound) {
            try await fileSystem.createDirectory(missing.appending("child"))
        }
        try await requireMissing(context, missing, "after a createDirectory below it failed")
    }

    @Sendable private static func c24(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let file = try directory.appending("file")
        try await fileSystem.writeSized(file, bytes(1, 10))
        try await fileSystem.remove(file)
        try await requireMissing(context, file, "after remove")

        let empty = try directory.appending("empty")
        try await fileSystem.createDirectory(empty)
        try await fileSystem.remove(empty)
        try await requireMissing(context, empty, "after remove")

        let full = try directory.appending("full")
        let inside = try full.appending("file")
        try await fileSystem.createDirectory(full)
        try await fileSystem.writeSized(inside, bytes(2, 10))
        try await context.expect("remove of a directory that is not empty", \.isDirectoryNotEmpty) {
            try await fileSystem.remove(full)
        }
        try await context.requireContent(inside, bytes(2, 10))

        try await context.expect("remove of a missing path", \.isNotFound) {
            try await fileSystem.remove(file)
        }

        // The form that says the kind. A backend may ignore it, so a wrong one is not tried.
        try await fileSystem.writeSized(file, bytes(1, 10))
        try await fileSystem.remove(file, isDirectory: false)
        try await requireMissing(context, file, "after remove of a file")
        try await fileSystem.createDirectory(empty)
        try await fileSystem.remove(empty, isDirectory: true)
        try await requireMissing(context, empty, "after remove of an empty directory")
        try await context.expect("remove of a directory that is not empty, as a directory", \.isDirectoryNotEmpty) {
            try await fileSystem.remove(full, isDirectory: true)
        }
        try await context.requireContent(inside, bytes(2, 10))
        for isDirectory in [false, true] {
            try await context.expect("remove of a missing path with isDirectory \(isDirectory)", \.isNotFound) {
                try await fileSystem.remove(file, isDirectory: isDirectory)
            }
        }
    }

    @Sendable private static func c25(_ context: ConformanceContext) async throws {
        guard context.capabilities.symlinks else { try context.skip("no symlinks") }
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let file = try directory.appending("file")
        try await fileSystem.writeSized(file, bytes(1, 10))
        let full = try directory.appending("full")
        let inside = try full.appending("file")
        try await fileSystem.createDirectory(full)
        try await fileSystem.writeSized(inside, bytes(2, 10))

        for target in ["file", "full"] {
            let link = try directory.appending("link-to-\(target)")
            if context.subject.refusesToMakeLinks {
                try await requireRefusedLink(context, link, to: target)
                continue
            }
            try await fileSystem.createSymlink(at: link, target: target)
            try await fileSystem.remove(link)
            try await requireMissing(context, link, "after remove of the link")
        }
        try await context.requireContent(file, bytes(1, 10))
        try await context.requireContent(inside, bytes(2, 10))
    }

    /// The only check that depends on `overwrite: false`.
    @Sendable private static func c26(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let file = try directory.appending("file")
        let moved = try directory.appending("moved")
        try await fileSystem.writeSized(file, bytes(1, 10))
        try await fileSystem.rename(file, to: moved, overwrite: false)
        try await requireMissing(context, file, "after rename")
        try await context.requireContent(moved, bytes(1, 10))

        let full = try directory.appending("full")
        let movedFull = try directory.appending("moved-full")
        try await fileSystem.createDirectory(full)
        try await fileSystem.writeSized(full.appending("file"), bytes(2, 10))
        if context.subject.hasImpliedFolders {
            try await context.expectUnsupported("rename of a folder") {
                try await fileSystem.rename(full, to: movedFull, overwrite: false)
            }
            try await requireMissing(context, movedFull, "after a refused rename")
            try await context.requireContent(full.appending("file"), bytes(2, 10))
        } else {
            try await fileSystem.rename(full, to: movedFull, overwrite: false)
            try await requireMissing(context, full, "after rename")
            try await context.requireContent(movedFull.appending("file"), bytes(2, 10))
        }

        let target = try directory.appending("target")
        try await fileSystem.writeSized(target, bytes(3, 20))
        try await context.expect("rename onto an existing file without overwrite", \.isAlreadyExists) {
            try await fileSystem.rename(moved, to: target, overwrite: false)
        }
        try await context.requireContent(moved, bytes(1, 10))
        try await context.requireContent(target, bytes(3, 20))
    }

    @Sendable private static func c27(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let source = try directory.appending("source")
        let target = try directory.appending("target")
        // Of different lengths, so that a part of one is never the other.
        let old = bytes(1, 3000)
        let new = bytes(2, 2000)
        let replace = { @Sendable (content: Data) in
            try await fileSystem.writeSized(source, content)
            try await fileSystem.rename(source, to: target, overwrite: true)
        }
        try await fileSystem.writeSized(target, old)
        try await replace(new)
        try await requireMissing(context, source, "after rename")
        try await context.requireContent(target, new)
        guard context.capabilities.atomicRename else { return }

        let requireOldOrNew = { @Sendable in
            let seen = try await context.read(target, limit: UInt64(old.count))
            try context.require(
                seen == old || seen == new, "a reader saw \(seen.count) bytes that are neither file during rename")
        }
        let finished = Flag()
        try await requireOldOrNew()
        async let writer: Void = {
            defer { finished.set() }
            for repetition in 0..<200 {
                try await replace(repetition.isMultiple(of: 2) ? old : new)
            }
        }()
        repeat {
            try await requireOldOrNew()
        } while !finished.isSet
        try await writer
    }

    @Sendable private static func c28(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let target = try directory.appending("target")
        try await context.expect("rename of a missing source", \.isNotFound) {
            try await fileSystem.rename(directory.appending("missing"), to: target, overwrite: true)
        }
        try await requireMissing(context, target, "after a rename that failed")

        let file = try directory.appending("file")
        try await fileSystem.writeSized(file, bytes(1, 10))
        try await fileSystem.rename(file, to: file, overwrite: true)
        try await context.requireContent(file, bytes(1, 10))
    }

    // MARK: - Optional operations

    /// `owner` and `group` are not tried: `protocols.md` lets SFTP and SCP set them, `architecture.md` section 4.3 calls
    /// `owner` local only, and no capability says which holds.
    @Sendable private static func c29(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let capabilities = context.capabilities
        let path = try await context.directory().appending("file")
        try await fileSystem.writeSized(path, bytes(1, 10))
        // 2001-02-03 04:05:06 UTC: far from now, and not on a whole minute.
        let modified = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
        let mode: UInt16 = 0o700

        let refuse = { @Sendable (field: String, changes: AttributeChanges) in
            let before = try await fileSystem.stat(path, followSymlinks: false)
            let namesTheField: @Sendable (VFSError) -> Bool = { $0 == .unsupported(operation: field) }
            try await context.expect("setting \(field)", namesTheField) {
                try await fileSystem.setAttributes(path, changes)
            }
            let after = try await fileSystem.stat(path, followSymlinks: false)
            try context.require(
                after.modified == before.modified && after.permissions?.mode == before.permissions?.mode,
                "a refused change of \(field) applied something: \(before) became \(after)")
        }

        if capabilities.setModified {
            let before = try await fileSystem.stat(path, followSymlinks: false)
            try await fileSystem.setAttributes(path, AttributeChanges(modified: modified))
            let after = try await fileSystem.stat(path, followSymlinks: false)
            try context.requireModified(after.modified, modified)
            try context.require(
                after.permissions?.mode == before.permissions?.mode, "setting modified changed the mode")
        } else {
            try await refuse("modified", AttributeChanges(modified: modified))
        }

        if capabilities.posixPermissions {
            let before = try await fileSystem.stat(path, followSymlinks: false)
            try await fileSystem.setAttributes(path, AttributeChanges(permissions: mode))
            let after = try await fileSystem.stat(path, followSymlinks: false)
            try context.requireMode(after.permissions?.mode, mode)
            try context.require(after.modified == before.modified, "setting permissions changed modified")
        } else {
            try await refuse("permissions", AttributeChanges(permissions: mode))
        }

        // A change that could be made, together with one that cannot, is not made either.
        let other = Timestamp(seconds: 1_015_218_367, nanoseconds: 0, precision: .second, zoneKnown: true)
        switch (capabilities.setModified, capabilities.posixPermissions) {
        case (true, false): try await refuse("permissions", AttributeChanges(modified: other, permissions: 0o777))
        case (false, true): try await refuse("modified", AttributeChanges(modified: other, permissions: 0o777))
        default: break
        }

        // These fields are local only (`architecture.md` section 4.3).
        guard context.subject.isRemote else { return }
        let supported = AttributeChanges(
            modified: capabilities.setModified ? other : nil,
            permissions: capabilities.posixPermissions ? 0o777 : nil)
        var created = supported
        created.created = other
        try await refuse("created", created)
        var locked = supported
        locked.locked = true
        try await refuse("locked", locked)
        var tags = supported
        tags.tags = ["tag"]
        try await refuse("tags", tags)
    }

    @Sendable private static func c30(_ context: ConformanceContext) async throws {
        let directory = try await context.directory()
        try await checkCopy(context, directory)
        try await checkChecksums(context, directory)
        try await checkFreeSpace(context, directory)
        try await checkTrash(context, directory)
    }

    private static func checkCopy(_ context: ConformanceContext, _ directory: VFSPath) async throws {
        let fileSystem = context.fileSystem
        let source = try directory.appending("source")
        let copy = try directory.appending("copy")
        let content = bytes(1, 300_000)
        try await fileSystem.writeSized(source, content)
        guard context.capabilities.copyWithinFileSystem else {
            try await context.expectUnsupported("copyWithinFileSystem") {
                try await fileSystem.copyWithinFileSystem(source, to: copy, progress: nil)
            }
            return try await requireMissing(context, copy, "after an unsupported copy")
        }
        let progress = Recorder<UInt64>()
        try await fileSystem.copyWithinFileSystem(source, to: copy) { progress.append($0) }
        let reported = progress.values
        try context.require(
            zip(reported, reported.dropFirst()).allSatisfy { $0 <= $1 } && reported.allSatisfy { $0 <= content.count },
            "progress of a copy of \(content.count) bytes reported \(reported)")
        try await context.requireContent(copy, content)
        try await fileSystem.writeSized(source, bytes(2, 10), options: WriteOptions(mode: .truncate))
        try await context.requireContent(copy, content)
    }

    private static func checkChecksums(_ context: ConformanceContext, _ directory: VFSPath) async throws {
        let fileSystem = context.fileSystem
        let path = try directory.appending("checksummed")
        let content = bytes(3, 100_000)
        try await fileSystem.writeSized(path, content)
        for algorithm: ChecksumAlgorithm in [.crc32, .crc32c, .md5, .sha1, .sha256] {
            guard context.capabilities.checksums.contains(algorithm) else {
                try await context.expectUnsupported("checksum \(algorithm)") {
                    _ = try await fileSystem.checksum(path, algorithm: algorithm)
                }
                continue
            }
            let checksum = try await fileSystem.checksum(path, algorithm: algorithm)
            try context.require(
                checksum == Digest.of(content, algorithm), "the \(algorithm) checksum is not that of the file")
        }
    }

    private static func checkFreeSpace(_ context: ConformanceContext, _ directory: VFSPath) async throws {
        guard context.capabilities.freeSpace else {
            return try await context.expectUnsupported("freeSpace") {
                _ = try await context.fileSystem.freeSpace(at: directory)
            }
        }
        let free = try await context.fileSystem.freeSpace(at: directory)
        try context.require(free > 0, "there is no free space")
    }

    private static func checkTrash(_ context: ConformanceContext, _ directory: VFSPath) async throws {
        let fileSystem = context.fileSystem
        let path = try directory.appending("trashed-\(UUID().uuidString)")
        let content = bytes(4, 10)
        try await fileSystem.writeSized(path, content)
        guard context.capabilities.trash else {
            try await context.expectUnsupported("trash") { _ = try await fileSystem.trash(path) }
            return try await context.requireContent(path, content)
        }
        let trashed = try await fileSystem.trash(path)
        try await requireMissing(context, path, "after trash")
        let listed = try await context.entries(directory).map(\.name)
        try context.require(!path.components.suffix(1).contains(where: listed.contains), "a trashed file is listed")
        guard let trashed else { return }
        try await context.requireContent(trashed, content)
        // So that a run leaves nothing in the user's Trash.
        try? await fileSystem.remove(trashed)
    }

    // MARK: - Names

    @Sendable private static func c32(_ context: ConformanceContext) async throws {
        let subject = context.subject
        if context.capabilities.readOnly {
            let directory = try context.seed(SeedTree.namesDirectory)
            let listed = try await context.entries(directory).map(\.name)
            let expected = SeedTree.specialNames.map(subject.normalise)
            try context.require(
                listed.count == expected.count && Set(listed) == Set(expected),
                "the names directory lists \(listed.map { Array($0.raw) })")
            for file in SeedTree.namedFiles {
                try await context.requireContent(directory.appending(file.name), file.content)
            }
            return
        }
        for file in SeedTree.namedFiles {
            // A directory each: a server that normalises names may give two of them one name.
            let directory = try await context.directory()
            let path = try directory.appending(file.name)
            if subject.refusedNames.contains(file.name) {
                try await context.expect("openWrite of \(file.name.display)", \.isNameInvalid) {
                    try await context.fileSystem.writeSized(path, file.content)
                }
                continue
            }
            try await context.writer.writeSized(path, file.content)
            let listed = try await context.entries(directory).map(\.name)
            let expected = subject.normalise(file.name)
            try context.require(
                listed == [expected],
                "\(file.name.display) is listed as \(listed.map { Array($0.raw) }), not \(Array(expected.raw))")
            try await context.requireContent(path, file.content)
        }
    }

    @Sendable private static func c33(_ context: ConformanceContext) async throws {
        let writer = context.writer
        let directory = try await context.directory()
        let lower = try directory.appending("a.txt")
        let upper = try directory.appending("A.txt")
        try await writer.writeSized(lower, bytes(1, 10))
        guard context.capabilities.caseSensitive else {
            try await context.expect("creating a name that differs in case only", \.isAlreadyExists) {
                try await writer.writeSized(upper, bytes(2, 20))
            }
            return try await context.requireContent(lower, bytes(1, 10))
        }
        try await writer.writeSized(upper, bytes(2, 20))
        try await context.requireContent(lower, bytes(1, 10))
        try await context.requireContent(upper, bytes(2, 20))
    }

    /// `FileName` cannot reach a server but through a `VFSPath`, so this is where the rejection happens.
    @Sendable private static func c40(_ context: ConformanceContext) async throws {
        for text in ["a/b", "/", "a\0b", "\0"] {
            let name = FileName(raw: Data(text.utf8))
            try await context.expect("a path with the component \(Array(name.raw))", \.isNameInvalid) {
                _ = try context.subject.scratch.appending(name)
            }
        }
    }

    /// That `makeName` sends nothing to the server cannot be seen through `FileSystem`.
    @Sendable private static func c41(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let subject = context.subject
        for (index, special) in SeedTree.specialNames.enumerated() where !subject.refusedNames.contains(special) {
            let text = special.display
            let name = try await fileSystem.makeName(text)
            // Bytes, because String equality does not tell composed from decomposed text.
            let allowed = [Array(text.utf8), Array(subject.normalise(special).display.utf8)]
            try context.require(
                allowed.contains(Array(name.display.utf8)),
                "makeName(\(text)) displays as \(Array(name.display.utf8))")

            let directory = try await context.directory()
            let content = bytes(UInt64(index), 16)
            let path = try directory.appending(name)
            try await fileSystem.writeSized(path, content)
            let listed = try await context.entries(directory).map(\.name)
            try context.require(
                listed == [subject.normalise(name)] && allowed.contains(Array(listed[0].display.utf8)),
                "\(text) is listed as \(listed.map { Array($0.raw) }), not \(Array(name.raw))")
            try await context.requireContent(path, content)
        }

        let invalid =
            ["", ".", "..", "a/b", "a\0b"] + [subject.unrepresentableName].compactMap { $0 }
            + subject.refusedNames.map(\.display)
        for text in invalid {
            try await context.expect("makeName of \(Array(text.utf8))", \.isNameInvalid) {
                _ = try await fileSystem.makeName(text)
            }
        }
    }

    // MARK: - Read-only, concurrency, links and bulk removal

    private struct Snapshot: Equatable {
        let kind: Entry.Kind
        let size: UInt64?
        let modified: Timestamp?
    }

    @Sendable private static func c34(_ context: ConformanceContext) async throws {
        guard context.capabilities.readOnly else { try context.skip("the file system is writable") }
        let fileSystem = context.fileSystem
        let before = try await snapshot(context, context.subject.seed)

        let file = try context.seed(SeedTree.mediumFile.name)
        let empty = try context.seed(SeedTree.emptyDirectory)
        let new = try context.seed(SeedTree.missing)
        let time = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
        let write = { @Sendable (path: VFSPath, mode: WriteOptions.Mode) in
            await (try fileSystem.openWrite(path, options: WriteOptions(mode: mode))).abort()
        }
        let calls: [(String, @Sendable () async throws -> Void)] = [
            ("openWrite with mode create", { try await write(new, .create) }),
            ("openWrite with mode truncate", { try await write(file, .truncate) }),
            ("openWrite with mode resume", { try await write(file, .resume(at: SeedTree.mediumFile.size)) }),
            ("createDirectory", { try await fileSystem.createDirectory(new) }),
            ("remove of a file", { try await fileSystem.remove(file) }),
            ("remove of a directory", { try await fileSystem.remove(empty) }),
            ("remove of a file by its kind", { try await fileSystem.remove(file, isDirectory: false) }),
            ("remove of a directory by its kind", { try await fileSystem.remove(empty, isDirectory: true) }),
            ("rename", { try await fileSystem.rename(file, to: new, overwrite: true) }),
            (
                "setAttributes",
                { try await fileSystem.setAttributes(file, AttributeChanges(modified: time, permissions: 0o700)) }
            ),
            ("copyWithinFileSystem", { try await fileSystem.copyWithinFileSystem(file, to: new, progress: nil) }),
            ("trash", { _ = try await fileSystem.trash(file) }),
            ("removeMany", { _ = try await fileSystem.removeMany([file]) }),
            ("createSymlink", { try await fileSystem.createSymlink(at: new, target: "target") }),
        ]
        let isReadOnly: @Sendable (VFSError) -> Bool = { $0 == .readOnly }
        for (what, call) in calls {
            try await context.expect(what, isReadOnly, from: call)
        }

        let after = try await snapshot(context, context.subject.seed)
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
        try context.require(
            changed.isEmpty,
            "the seed tree changed at \(changed.prefix(5).map { $0.components.last?.display ?? "/" })")
    }

    private static func snapshot(_ context: ConformanceContext, _ directory: VFSPath) async throws
        -> [VFSPath: Snapshot]
    {
        var result: [VFSPath: Snapshot] = [:]
        for entry in try await context.entries(directory) {
            let path = try directory.appending(entry.name)
            result[path] = Snapshot(kind: entry.kind, size: entry.size, modified: entry.modified)
            if entry.kind == .directory {
                result.merge(try await snapshot(context, path)) { first, _ in first }
            }
        }
        return result
    }

    @Sendable private static func c36(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let limit = context.capabilities.maxConcurrentOperations
        let directory = try await context.directory()
        let file = try directory.appending("file")
        let content = bytes(1, 100_000)
        try await fileSystem.writeSized(file, content)

        let operation = { @Sendable (index: Int) in
            switch index % 4 {
            case 0: _ = try await fileSystem.stat(file, followSymlinks: false)
            case 1: _ = try await context.fileSystem.entries(directory)
            case 2: try await context.requireContent(file, content)
            default: try await fileSystem.writeSized(directory.appending("written-\(index)"), content)
            }
        }
        // One more than the limit. Which of them is the extra one cannot be seen, so one of all may be rejected.
        let rejected = try await context.within(.seconds(60), "\(limit + 1) concurrent operations") {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for index in 0...limit {
                    group.addTask {
                        do {
                            try await operation(index)
                            return 0
                        } catch VFSError.serverBusy {
                            return 1
                        }
                    }
                }
                return try await group.reduce(0, +)
            }
        }
        try context.require(rejected <= 1, "\(rejected) of \(limit + 1) operations were rejected with serverBusy")
    }

    @Sendable private static func c42(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        guard context.capabilities.symlinks else {
            return try await requireRefusedLink(context, directory.appending("link"), to: "target")
        }
        let file = try directory.appending("file")
        try await fileSystem.writeSized(file, bytes(1, 10))
        let requireLink = { @Sendable (path: VFSPath, target: String) in
            let entry = try await fileSystem.stat(path, followSymlinks: false)
            try context.require(
                entry.kind == .symlink && entry.symlinkTarget.map { Array($0.utf8) } == Array(target.utf8),
                "the link to \(target) is a \(entry.kind) to \(entry.symlinkTarget ?? "nothing")")
        }
        let makesLinks = !context.subject.refusesToMakeLinks
        let targets = [("relative", "file"), ("absolute", "/absolute/target"), ("dangling", "missing")]
        for (name, target) in targets {
            let link = try directory.appending(name)
            if makesLinks {
                try await fileSystem.createSymlink(at: link, target: target)
                try await requireLink(link, target)
            } else {
                try await requireRefusedLink(context, link, to: target)
            }
        }
        let dangling = try directory.appending("dangling")
        for path in makesLinks ? [file, dangling] : [file] {
            try await context.expect("createSymlink on an existing path", \.isAlreadyExists) {
                try await fileSystem.createSymlink(at: path, target: "other")
            }
        }
        try await context.requireContent(file, bytes(1, 10))
        if makesLinks { try await requireLink(dangling, "missing") }
    }

    private static func requireRefusedLink(_ context: ConformanceContext, _ link: VFSPath, to target: String)
        async throws
    {
        try await context.expectUnsupported("createSymlink to \(target)") {
            try await context.fileSystem.createSymlink(at: link, target: target)
        }
        try await requireMissing(context, link, "after an unsupported createSymlink")
    }

    @Sendable private static func c43(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let content = bytes(1, 1)
        guard context.capabilities.bulkRemove else {
            let file = try directory.appending("file")
            try await fileSystem.writeSized(file, content)
            try await context.expectUnsupported("removeMany") { _ = try await fileSystem.removeMany([file]) }
            return try await context.requireContent(file, content)
        }
        let paths = try (0..<2500).map { try directory.appending("file-\($0)") }
        for path in paths { try await fileSystem.writeSized(path, content) }
        let failures = try await fileSystem.removeMany(paths)
        try context.require(failures.isEmpty, "removeMany of \(paths.count) files returned \(failures.count) failures")
        let left = try await context.entries(directory)
        try context.require(left.isEmpty, "removeMany left \(left.count) of \(paths.count) files")

        let removable = try ["first", "last"].map { try directory.appending($0) }
        for path in removable { try await fileSystem.writeSized(path, content) }
        let missing = try directory.appending(SeedTree.missing)
        let denied = context.subject.deniedFile
        let mixed = [removable[0], missing] + [denied].compactMap { $0 } + [removable[1]]
        let refused = try await fileSystem.removeMany(mixed)
        // A server can count a missing path as removed (S3 DeleteObjects).
        try context.require(
            Set(refused.keys).isSubset(of: [missing, denied].compactMap { $0 })
                && refused[missing]?.isNotFound != false
                && denied.map { refused[$0]?.isPermissionDenied == true } != false,
            "removeMany with a missing and a denied path returned \(refused)")
        for path in removable {
            try await requireMissing(context, path, "after removeMany")
        }
    }

    // MARK: - Helpers

    private final class Flag: Sendable {
        private let value = Mutex(false)

        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }

    private static func requireMissing(_ context: ConformanceContext, _ path: VFSPath, _ when: String) async throws {
        try await context.expect("stat of \(path.components.last?.display ?? "/") \(when)", \.isNotFound) {
            _ = try await context.fileSystem.stat(path, followSymlinks: false)
        }
    }
}
