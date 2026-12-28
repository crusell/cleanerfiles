#if canImport(Darwin)
    import Darwin
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Files are prepared and checked with `DiskFileSystem` and direct system calls, never with `LocalFS`.
    @Suite(.tags(.localDisk, .local), DiskImageTrait([.apfs, .exFAT]))
    struct LocalDisk_Local_Mutations {
        private let disk = DiskFileSystem()

        /// Makes a new directory on the image of the running suite.
        static func directory(_ format: VolumeFormat) async throws -> VFSPath {
            let mountPoint = try #require(DiskImages.current?.mountPoints[format])
            let path = try DiskFileSystem.path(mountPoint).appending("test-\(UUID().uuidString)")
            try await DiskFileSystem().createDirectory(path)
            return path
        }

        // MARK: - Capabilities

        /// What `capabilities(at:)` says about the operations that change something, and about `checksum` and
        /// `freeSpace`. What is trashed is on a test image.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func capabilitiesThatAreClaimedHold(_ format: VolumeFormat) async throws {
            let directory = try await Self.directory(format)
            let fileSystem = LocalFS()
            let capabilities = try await fileSystem.capabilities(at: directory)
            #expect(capabilities.resumeWrite && capabilities.atomicRename && capabilities.freeSpace)
            #expect(capabilities.setModifiedOnWrite && capabilities.setModified)
            #expect(capabilities.posixPermissions == (format == .apfs))
            #expect(capabilities.symlinks == (format == .apfs))
            #expect(capabilities.checksums == [.crc32, .crc32c, .md5, .sha1, .sha256])

            // resumeWrite and setModifiedOnWrite
            let file = try directory.appending("file")
            let sink = try await fileSystem.openWrite(file, options: WriteOptions(mode: .create))
            try await sink.write(Data("orig".utf8))
            await sink.abort()
            let written = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
            try await fileSystem.writeFile(
                file, Data("inal".utf8), options: WriteOptions(mode: .resume(at: 4), modified: written))
            #expect(try contents(of: directory) == ["file": "original"])
            #expect(try itemStatus(file).st_mtimespec.tv_sec == 981_173_106)

            // setModified and posixPermissions
            let set = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
            let permissions: UInt16? = capabilities.posixPermissions ? 0o640 : nil
            try await fileSystem.setAttributes(file, AttributeChanges(modified: set, permissions: permissions))
            #expect(try itemStatus(file).st_mtimespec.tv_sec == 1_000_000_000)
            if let permissions { #expect(try itemStatus(file).st_mode & 0o7777 == permissions) }

            for algorithm in capabilities.checksums {
                let expected = Digest.of(Data("original".utf8), algorithm)
                #expect(try await fileSystem.checksum(file, algorithm: algorithm) == expected, "\(algorithm)")
            }

            if capabilities.symlinks {
                let link = try directory.appending("link")
                try await fileSystem.createSymlink(at: link, target: "file")
                #expect(try contents(of: directory) == ["file": "original", "link": "symlink to file"])
            }

            var volume = statfs()
            try #require(statfs(DiskFileSystem.filePath(directory), &volume) == 0)
            let free = try await fileSystem.freeSpace(at: directory)
            #expect(free > 0 && free <= UInt64(volume.f_blocks) * UInt64(volume.f_bsize))

            // copyWithinFileSystem
            #expect(capabilities.copyWithinFileSystem && capabilities.trash)
            let copy = try directory.appending("copy")
            try await fileSystem.copyWithinFileSystem(file, to: copy, progress: nil)
            #expect(try contents(of: directory)["copy"] == "original")

            // Everything below trashes, which on the volume of the home folder would fill the user's own Trash.
            let home = try DiskFileSystem.path(NSHomeDirectory())
            try #require(try itemStatus(directory).st_dev != itemStatus(home).st_dev)

            // trash
            let trashed = try #require(try await fileSystem.trash(copy))
            #expect(try contents(of: directory)["copy"] == nil)
            #expect(try fileContent(of: trashed) == Data("original".utf8))

            // atomicRename: C27 reads the target while it is replaced, because the capability is claimed. C30 asks
            // for copyWithinFileSystem, checksum, freeSpace and trash as every backend is asked.
            let subject = ConformanceSubject(
                name: "LocalFS on \(format)", id: .local, scratch: directory, seed: directory,
                connect: { LocalFS() })
            for id in ["C27", "C30"] {
                let check = try #require(Conformance.checks.first { $0.id == id })
                #expect(await check.verify(subject) == .passed, "\(id)")
            }
        }

        // MARK: - Errors and effects of each operation

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func namespaceCreateDirectory(_ format: VolumeFormat) async throws {
            let directory = try await Self.directory(format)
            let new = try directory.appending("new")
            try await LocalFS().createDirectory(new)
            #expect(try contents(of: directory) == ["new": "directory"])
            if format == .apfs {
                let mask = umask(0)
                umask(mask)
                #expect(try itemStatus(new).st_mode & 0o777 == 0o777 & ~mask)
            }

            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("x".utf8))
            for path in [new, file] {
                await #expect(throws: VFSError.alreadyExists(path)) { try await LocalFS().createDirectory(path) }
            }
            let parent = try directory.appending("missing")
            await #expect(throws: VFSError.notFound(parent)) {
                try await LocalFS().createDirectory(parent.appending("child"))
            }
            await #expect(throws: VFSError.notADirectory(file)) {
                try await LocalFS().createDirectory(file.appending("child"))
            }
            await #expect(throws: VFSError.alreadyExists(.root)) { try await LocalFS().createDirectory(.root) }
            #expect(try contents(of: directory) == ["new": "directory", "file": "x"])
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func namespaceRemove(_ format: VolumeFormat) async throws {
            let directory = try await Self.directory(format)
            let file = try directory.appending("file")
            let empty = try directory.appending("empty")
            let full = try directory.appending("full")
            try await disk.writeFile(file, Data("x".utf8))
            try await disk.createDirectory(empty)
            try await disk.createDirectory(full)
            try await disk.writeFile(full.appending("child"), Data("y".utf8))
            try await LocalFS().remove(file)
            try await LocalFS().remove(empty)
            await #expect(throws: VFSError.directoryNotEmpty(full)) { try await LocalFS().remove(full) }
            await #expect(throws: VFSError.notFound(file)) { try await LocalFS().remove(file) }
            await #expect(throws: VFSError.permissionDenied(.root)) { try await LocalFS().remove(.root) }
            #expect(try contents(of: directory) == ["full": "directory", "full/child": "y"])
        }

        @Test func namespaceRemoveOfASymlinkLeavesItsTarget() async throws {
            let directory = try await Self.directory(.apfs)
            try await disk.writeFile(directory.appending("file"), Data("x".utf8))
            try await disk.createDirectory(directory.appending("folder"))
            for target in ["file", "folder", "missing"] {
                let link = try directory.appending("link")
                try await disk.createSymlink(at: link, target: target)
                try await LocalFS().remove(link)
            }
            #expect(try contents(of: directory) == ["file": "x", "folder": "directory"])
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT], [false, true])
        func namespaceRename(_ format: VolumeFormat, _ overwrite: Bool) async throws {
            let directory = try await Self.directory(format)
            let other = try directory.appending("other")
            let file = try directory.appending("file")
            let folder = try directory.appending("folder")
            try await disk.createDirectory(other)
            try await disk.createDirectory(folder)
            try await disk.writeFile(folder.appending("child"), Data("y".utf8))
            try await disk.writeFile(file, Data("x".utf8))
            try await LocalFS().rename(file, to: other.appending("moved"), overwrite: overwrite)
            try await LocalFS().rename(folder, to: other.appending("folder"), overwrite: overwrite)
            let moved = [
                "other": "directory", "other/moved": "x", "other/folder": "directory", "other/folder/child": "y",
            ]
            #expect(try contents(of: directory) == moved)

            await #expect(throws: VFSError.notFound(file)) {
                try await LocalFS().rename(file, to: other.appending("moved"), overwrite: overwrite)
            }
            let missing = try directory.appending("missing")
            await #expect(throws: VFSError.notFound(missing)) {
                try await LocalFS().rename(
                    other.appending("moved"), to: missing.appending("moved"), overwrite: overwrite)
            }
            for (from, to) in [(VFSPath.root, missing), (other, .root)] {
                await #expect(throws: VFSError.permissionDenied(.root)) {
                    try await LocalFS().rename(from, to: to, overwrite: overwrite)
                }
            }
            #expect(try contents(of: directory) == moved)
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func namespaceRenameOntoAnExistingItem(_ format: VolumeFormat) async throws {
            let directory = try await Self.directory(format)
            let source = try directory.appending("source")
            let target = try directory.appending("target")
            let folder = try directory.appending("folder")
            let full = try directory.appending("full")
            try await disk.writeFile(source, Data("new".utf8))
            try await disk.writeFile(target, Data("target".utf8))
            try await disk.createDirectory(folder)
            try await disk.createDirectory(full)
            try await disk.writeFile(full.appending("child"), Data("y".utf8))
            let before = try contents(of: directory)
            for (from, to) in [(source, target), (source, folder), (folder, target), (folder, full)] {
                await #expect(throws: VFSError.alreadyExists(to)) {
                    try await LocalFS().rename(from, to: to, overwrite: false)
                }
            }
            for (from, to, error) in [
                (source, folder, VFSError.isADirectory(folder)), (folder, target, .notADirectory(target)),
                (folder, full, .directoryNotEmpty(full)),
            ] {
                await #expect(throws: error) { try await LocalFS().rename(from, to: to, overwrite: true) }
            }
            #expect(try contents(of: directory) == before)

            try await LocalFS().rename(source, to: target, overwrite: true)
            #expect(
                try contents(of: directory)
                    == ["target": "new", "folder": "directory", "full": "directory", "full/child": "y"])
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT], [false, true])
        func namespaceRenameToAnotherSpellingOfTheName(_ format: VolumeFormat, _ overwrite: Bool) async throws {
            let directory = try await Self.directory(format)
            let path = try directory.appending("readme.md")
            let folder = try directory.appending("folder")
            try await disk.writeFile(path, Data("x".utf8))
            try await disk.createDirectory(folder)
            try await LocalFS().rename(path, to: path, overwrite: overwrite)
            #expect(try contents(of: directory) == ["readme.md": "x", "folder": "directory"])
            try await LocalFS().rename(path, to: directory.appending("README.md"), overwrite: overwrite)
            try await LocalFS().rename(folder, to: directory.appending("FOLDER"), overwrite: overwrite)
            #expect(try contents(of: directory) == ["README.md": "x", "FOLDER": "directory"])
        }

        /// Not `unsupported`, which tells the engine to copy and then delete.
        @Test(arguments: [VolumeFormat.apfs, .exFAT], [false, true])
        func namespaceRenameOfADirectoryIntoItself(_ format: VolumeFormat, _ overwrite: Bool) async throws {
            let directory = try await Self.directory(format)
            let folder = try directory.appending("folder")
            try await disk.createDirectory(folder)
            await #expect(throws: VFSError.nameInvalid("inside")) {
                try await LocalFS().rename(folder, to: folder.appending("inside"), overwrite: overwrite)
            }
            #expect(try contents(of: directory) == ["folder": "directory"])
        }

        /// `rename(2)` reports success for these and leaves both names.
        @Test(arguments: [false, true])
        func namespaceRenameOntoAHardLinkOfTheSameFile(_ overwrite: Bool) async throws {
            let directory = try await Self.directory(.apfs)
            let first = try directory.appending("first")
            let second = try directory.appending("second")
            try await disk.writeFile(first, Data("x".utf8))
            try #require(link(DiskFileSystem.filePath(first), DiskFileSystem.filePath(second)) == 0)
            await #expect(throws: VFSError.alreadyExists(second)) {
                try await LocalFS().rename(first, to: second, overwrite: overwrite)
            }
            #expect(try contents(of: directory) == ["first": "x", "second": "x"])
        }

        @Test(arguments: [false, true])
        func namespaceRenameAcrossVolumes(_ overwrite: Bool) async throws {
            let source = try await Self.directory(.apfs)
            let target = try await Self.directory(.exFAT)
            for (from, to) in [(source, target), (target, source)] {
                let file = try from.appending("file")
                try await disk.writeFile(file, Data("x".utf8))
                await #expect(throws: VFSError.unsupported(operation: "rename across volumes")) {
                    try await LocalFS().rename(file, to: to.appending("moved"), overwrite: overwrite)
                }
                #expect(try contents(of: from) == ["file": "x"])
                try await disk.remove(file)
                #expect(try contents(of: to) == [:])
            }
        }

        @Test func namespaceALockedItemIsNotUnlocked() async throws {
            let directory = try await Self.directory(.apfs)
            let locked = try directory.appending("locked")
            let other = try directory.appending("other")
            try await disk.writeFile(locked, Data("x".utf8))
            try await disk.writeFile(other, Data("y".utf8))
            try #require(chflags(DiskFileSystem.filePath(locked), UInt32(UF_IMMUTABLE)) == 0)
            await #expect(throws: VFSError.permissionDenied(locked)) { try await LocalFS().remove(locked) }
            for overwrite in [false, true] {
                await #expect(throws: VFSError.permissionDenied(locked)) {
                    try await LocalFS().rename(locked, to: directory.appending("moved"), overwrite: overwrite)
                }
            }
            await #expect(throws: VFSError.permissionDenied(locked)) {
                try await LocalFS().rename(other, to: locked, overwrite: true)
            }
            #expect(try itemStatus(locked).st_flags & UInt32(UF_IMMUTABLE) != 0)
            #expect(try contents(of: directory) == ["locked": "x", "other": "y"])
        }

        @Test func namespaceCreateSymlink() async throws {
            let directory = try await Self.directory(.apfs)
            let targets = ["relative": "../a/./b", "absolute": "/usr/bin", "dangling": "no/such\u{E9} "]
            for (name, target) in targets {
                try await LocalFS().createSymlink(at: directory.appending(name), target: target)
            }
            #expect(try contents(of: directory) == targets.mapValues { "symlink to \($0)" })

            for name in targets.keys {
                let path = try directory.appending(name)
                await #expect(throws: VFSError.alreadyExists(path)) {
                    try await LocalFS().createSymlink(at: path, target: "other")
                }
            }
            for target in ["", "a\0b"] {
                await #expect(throws: VFSError.nameInvalid(target)) {
                    try await LocalFS().createSymlink(at: directory.appending("new"), target: target)
                }
            }
            #expect(try contents(of: directory) == targets.mapValues { "symlink to \($0)" })
        }

        @Test func namespaceCreateSymlinkOnExFAT() async throws {
            let directory = try await Self.directory(.exFAT)
            await #expect(throws: VFSError.unsupported(operation: "createSymlink")) {
                try await LocalFS().createSymlink(at: directory.appending("link"), target: "target")
            }
            #expect(try contents(of: directory) == [:])
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func namespaceANameThatIsNotUTF8(_ format: VolumeFormat) async throws {
            let directory = try await Self.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("x".utf8))
            let path = try directory.appending(FileName(raw: Data([0x61, 0xFF])))
            await #expect(throws: VFSError.nameInvalid("a\u{FFFD}")) { try await LocalFS().createDirectory(path) }
            for overwrite in [false, true] {
                await #expect(throws: VFSError.nameInvalid("a\u{FFFD}")) {
                    try await LocalFS().rename(file, to: path, overwrite: overwrite)
                }
            }
            #expect(try contents(of: directory) == ["file": "x"])
        }

        // MARK: - The way to the item

        /// `/tmp` and `/var` are symlinks.
        @Test(arguments: ["/tmp", "/var/tmp"], ListingMethod.allCases)
        func namespaceBelowALinkOfTheSystem(_ parent: String, _ method: ListingMethod) async throws {
            let directory = try DiskFileSystem.path(parent).appending("cfm-mutations-\(UUID().uuidString)")
            let fileSystem = LocalFS(listing: method)
            try await fileSystem.createDirectory(directory)
            try await withCleanup {
                let link = try directory.appending("link")
                try await fileSystem.createSymlink(at: link, target: "target")
                try await fileSystem.rename(link, to: directory.appending("moved"), overwrite: false)
                #expect(try contents(of: directory) == ["moved": "symlink to target"])
                try await fileSystem.remove(directory.appending("moved"))
            } cleanup: {
                try await DiskFileSystem().removeTree(directory)
            }
        }

        @Test(arguments: ListingMethod.allCases)
        func namespaceADirectoryOnTheWayNeedsNoReadPermission(_ method: ListingMethod) async throws {
            let directory = try await Self.directory(.apfs)
            let closed = try directory.appending("closed")
            let inside = try closed.appending("inside")
            try await disk.createDirectory(closed)
            try await disk.createDirectory(inside)
            try #require(chmod(DiskFileSystem.filePath(closed), 0o111) == 0)
            let fileSystem = LocalFS(listing: method)
            try await fileSystem.createDirectory(inside.appending("new"))
            try await fileSystem.createSymlink(at: inside.appending("link"), target: "target")
            try await fileSystem.rename(inside.appending("new"), to: inside.appending("moved"), overwrite: false)
            try await fileSystem.remove(inside.appending("link"))
            #expect(try contents(of: inside) == ["moved": "directory"])
        }

        // MARK: - The no-follow rule

        enum Operation: CaseIterable, Sendable {
            case createDirectory, remove, createSymlink, renameFrom, renameTo

            /// The item in the directory that is swapped.
            var name: String { self == .remove || self == .renameFrom ? "file" : "new" }

            /// `other` is a directory that nobody swaps, with a file `source`.
            func perform(_ fileSystem: LocalFS, in parent: VFSPath, _ other: VFSPath) async throws {
                let item = try parent.appending(name)
                switch self {
                case .createDirectory: try await fileSystem.createDirectory(item)
                case .remove: try await fileSystem.remove(item)
                case .createSymlink: try await fileSystem.createSymlink(at: item, target: "target")
                case .renameFrom: try await fileSystem.rename(item, to: other.appending("moved"), overwrite: true)
                case .renameTo: try await fileSystem.rename(other.appending("source"), to: item, overwrite: true)
                }
            }

            func applied(to contents: [String: String]) -> [String: String] {
                var contents = contents
                switch self {
                case .createDirectory: contents[name] = "directory"
                case .remove, .renameFrom: contents[name] = nil
                case .createSymlink: contents[name] = "symlink to target"
                case .renameTo: contents[name] = "source"
                }
                return contents
            }
        }

        /// Every operation would succeed in `place` and in `victim`.
        private func prepare() async throws -> (swap: DirectorySwap, other: VFSPath) {
            let directory = try await Self.directory(.apfs)
            let swap = try await DirectorySwap(in: directory)
            for (parent, text) in [(swap.place, "original"), (swap.victim, "victim")] {
                try await disk.writeFile(parent.appending("file"), Data(text.utf8))
                try await disk.createDirectory(parent.appending("folder"))
                try await disk.writeFile(parent.appending("folder").appending("file"), Data(text.utf8))
            }
            let other = try directory.appending("other")
            try await disk.createDirectory(other)
            try await disk.writeFile(other.appending("source"), Data("source".utf8))
            return (swap, other)
        }

        @Test(arguments: Operation.allCases, ListingMethod.allCases)
        func namespaceASymlinkInThePathIsRefused(_ operation: Operation, _ method: ListingMethod) async throws {
            let (swap, other) = try await prepare()
            let link = try swap.place.appending("link")
            try await disk.createSymlink(at: link, target: DiskFileSystem.filePath(swap.victim))
            let victim = try swap.victimContents()
            let others = try contents(of: other)
            for parent in [link, try link.appending("folder")] {
                await #expect(throws: VFSError.notADirectory(parent)) {
                    try await operation.perform(LocalFS(listing: method), in: parent, other)
                }
            }
            #expect(try swap.victimContents() == victim)
            #expect(try contents(of: other) == others)
        }

        @Test(arguments: Operation.allCases, ListingMethod.allCases)
        func namespaceASwapAfterTheParentWasOpened(_ operation: Operation, _ method: ListingMethod) async throws {
            let (swap, other) = try await prepare()
            let victim = try swap.victimContents()
            let original = try contents(of: swap.place)
            let fileSystem = LocalFS(
                listing: method, willBlock: swap.hook(at: try swap.place.appending(operation.name)))
            try await operation.perform(fileSystem, in: swap.place, other)
            #expect(swap.wasMade)
            #expect(try swap.movedContents() == operation.applied(to: original))
            #expect(try swap.victimContents() == victim)
        }

        @Test(arguments: Operation.allCases, ListingMethod.allCases)
        func namespaceASwapBeforeTheParentIsOpened(_ operation: Operation, _ method: ListingMethod) async throws {
            let (swap, other) = try await prepare()
            let victim = try swap.victimContents()
            let original = try contents(of: swap.place)
            let others = try contents(of: other)
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: swap.place))
            await #expect(throws: VFSError.notADirectory(swap.place)) {
                try await operation.perform(fileSystem, in: swap.place, other)
            }
            #expect(swap.wasMade)
            #expect(try swap.movedContents() == original)
            #expect(try swap.victimContents() == victim)
            #expect(try contents(of: other) == others)
        }
    }

    /// Replaces the directory `place` by a symlink to `victim` while an operation runs, as an attacker would. The
    /// original directory is then at `moved`.
    final class DirectorySwap: Sendable {
        let place, victim, moved: VFSPath
        private let state = Mutex((isDone: false, wasMade: false))

        /// Makes `place` and `victim`, both empty.
        init(in directory: VFSPath) async throws {
            place = try directory.appending("place")
            victim = try directory.appending("victim")
            moved = try directory.appending("moved")
            try await DiskFileSystem().createDirectory(place)
            try await DiskFileSystem().createDirectory(victim)
        }

        /// For `LocalFS(listing:willBlock:)`: swaps once, at the first call with `path`.
        func hook(at path: VFSPath) -> @Sendable (VFSPath) -> Void {
            { [self] in
                guard $0 == path else { return }
                state.withLock {
                    if $0.isDone { return }
                    let paths = [place, moved, victim].map(DiskFileSystem.filePath)
                    $0 = (true, rename(paths[0], paths[1]) == 0 && symlink(paths[2], paths[0]) == 0)
                }
            }
        }

        /// Whether both steps of the swap succeeded.
        var wasMade: Bool { state.withLock { $0.wasMade } }

        func victimContents() throws -> [String: String] { try contents(of: victim) }
        func movedContents() throws -> [String: String] { try contents(of: moved) }
    }

    /// The items at every depth: a file with its text, a symlink with its target. Without the files in which exFAT
    /// keeps extended attributes.
    func contents(of directory: VFSPath) throws -> [String: String] {
        let path = DiskFileSystem.filePath(directory)
        var contents: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: path)
        where !(name as NSString).lastPathComponent.hasPrefix("._") {
            let item = path + "/" + name
            switch try itemStatus(DiskFileSystem.path(item)).st_mode & S_IFMT {
            case S_IFDIR: contents[name] = "directory"
            case S_IFLNK:
                contents[name] = "symlink to " + (try FileManager.default.destinationOfSymbolicLink(atPath: item))
            default: contents[name] = String(decoding: try Data(contentsOf: URL(filePath: item)), as: UTF8.self)
            }
        }
        return contents
    }

    func fileContent(of file: VFSPath) throws -> Data {
        try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(file)))
    }

    func itemExists(_ path: VFSPath) -> Bool {
        var info = stat()
        return lstat(DiskFileSystem.filePath(path), &info) == 0
    }

    /// Of the item itself, also when it is a symlink.
    func itemStatus(_ path: VFSPath) throws -> stat {
        var info = stat()
        try #require(lstat(DiskFileSystem.filePath(path), &info) == 0)
        return info
    }
#endif
