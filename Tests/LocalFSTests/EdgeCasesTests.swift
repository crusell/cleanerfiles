#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Files are prepared with `DiskFileSystem`, and every volume is a test image.
    @Suite(.tags(.localDisk, .local), DiskImageTrait([.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT]))
    struct LocalDisk_Local_EdgeCases {
        private let disk = DiskFileSystem()

        @Test func everyMutationOnAReadOnlyImageFailsWithReadOnly() async throws {
            try await DiskImage.withScratchDirectory { images in
                let image = try await DiskImage.create(.apfs, in: images)
                let writable = try DiskFileSystem.path(try await image.attach())
                let built = try writable.appending("seed")
                try await disk.createDirectory(built)
                try await TreeBuilder.build(SeedTree.nodes(symlinks: true), in: built, on: disk)
                for path in [try built.appending("size-1"), try built.appending("missing").appending("file")] {
                    await #expect(throws: VFSError.unsupported(operation: "removeMany")) {
                        _ = try await LocalFS().removeMany([path])
                    }
                }
                try await image.detach()

                let root = try DiskFileSystem.path(try await image.attach(readOnly: true))
                let seed = try root.appending("seed")
                #expect(try await LocalFS().capabilities(at: seed).readOnly)
                let subject = ConformanceSubject(
                    name: "LocalFS read-only", id: .local, scratch: seed, seed: seed, connect: { LocalFS() })
                let check = try #require(Conformance.checks.first { $0.id == "C34" })
                // C34 calls `trash`.
                try requireOnTestImage(seed)
                #expect(await check.verify(subject) == .passed)
            }
        }

        // MARK: - Full volume

        /// On HFS+, so that the copy is made byte by byte and fails when a part is written.
        @Test func aCopyToAFullVolumeLeavesNoPartOfIt() async throws {
            let source = try await LocalDisk_Local_Mutations.directory(.apfs)
            let file = try source.appending("file")
            try await writeRandom(2 << 20, to: file)
            try await DiskImage.withScratchDirectory { images in
                let mountPoint = try await DiskImage.create(.hfsPlus, in: images, size: "8m").attach()
                let directory = try DiskFileSystem.path(mountPoint).appending("directory")
                try await disk.createDirectory(directory)
                func freeSpace() throws -> Int {
                    var volume = statfs()
                    try #require(statfs(mountPoint, &volume) == 0)
                    return Int(volume.f_bavail) * Int(volume.f_bsize)
                }
                try await writeRandom(try freeSpace() - 1 << 20, to: directory.appending("filler"))
                let free = try freeSpace()
                try #require(free > 512 << 10 && free < 3 << 19, "\(free) bytes")

                let progress = Recorder<UInt64>()
                await #expect(throws: VFSError.insufficientSpace) {
                    try await LocalFS().copyWithinFileSystem(file, to: directory.appending("copy")) {
                        progress.append($0)
                    }
                }
                #expect(!progress.values.isEmpty)  // a part was written
                #expect(try await rawNames(in: directory) == ["filler"])
            }
        }

        // MARK: - Permission denied

        /// On `folder/file`, except `list`, which is of the folder.
        enum Operation: Sendable {
            case list, stat, openRead, createDirectory, remove, rename, truncate, copy, trash

            func perform(folder: VFSPath, other: VFSPath) async throws {
                let fileSystem = LocalFS()
                let file = try folder.appending("file")
                switch self {
                case .list: for try await _ in fileSystem.list(folder) {}
                case .stat: _ = try await fileSystem.stat(file, followSymlinks: false)
                case .openRead: await (try fileSystem.openRead(file, offset: 0)).close()
                case .createDirectory: try await fileSystem.createDirectory(folder.appending("new"))
                case .remove: try await fileSystem.remove(file)
                case .rename: try await fileSystem.rename(file, to: other.appending("moved"), overwrite: false)
                case .truncate: await (try fileSystem.openWrite(file, options: WriteOptions(mode: .truncate))).abort()
                case .copy: try await fileSystem.copyWithinFileSystem(file, to: other.appending("copy"), progress: nil)
                case .trash:
                    try requireOnTestImage(file)
                    _ = try await fileSystem.trash(file)
                }
            }
        }

        enum Obstacle: CaseIterable, Sendable {
            case directoryWithoutAnyPermission, directoryWithoutExecutePermission, lockedFile, fileWithDenyDeleteACL

            /// The operations that it blocks, by the item that the error names. A change opens the folder first.
            var blocked: (ofFile: [Operation], ofFolder: [Operation]) {
                switch self {
                case .directoryWithoutAnyPermission:
                    ([.stat, .openRead], [.list, .createDirectory, .remove, .rename, .copy])
                case .directoryWithoutExecutePermission:
                    ([.stat, .openRead], [.createDirectory, .remove, .rename, .copy])
                // Its trash is in `LocalDisk_Local_Trash`, `aLockedItemStaysAndStaysLocked`.
                case .lockedFile: ([.remove, .rename, .truncate], [])
                // Not its copy, which takes the entry along (M2-T13 decides about that).
                case .fileWithDenyDeleteACL: ([.remove, .rename, .trash], [])
                }
            }

            func put(folder: VFSPath, file: VFSPath) throws {
                switch self {
                case .directoryWithoutAnyPermission: try #require(chmod(DiskFileSystem.filePath(folder), 0) == 0)
                case .directoryWithoutExecutePermission:
                    try #require(chmod(DiskFileSystem.filePath(folder), 0o600) == 0)
                case .lockedFile:
                    try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_IMMUTABLE)) == 0)
                case .fileWithDenyDeleteACL: try setACL("deny:delete", on: file)
                }
            }

            func lift(folder: VFSPath, file: VFSPath) throws {
                switch self {
                case .directoryWithoutAnyPermission, .directoryWithoutExecutePermission:
                    try #require(chmod(DiskFileSystem.filePath(folder), 0o755) == 0)
                case .lockedFile: try #require(chflags(DiskFileSystem.filePath(file), 0) == 0)
                case .fileWithDenyDeleteACL:
                    let empty = try #require(acl_init(0))
                    defer { acl_free(UnsafeMutableRawPointer(empty)) }
                    try #require(acl_set_file(DiskFileSystem.filePath(file), ACL_TYPE_EXTENDED, empty) == 0)
                }
            }
        }

        @Test(.enabled(if: getuid() != 0, "Permissions keep root from nothing"), arguments: Obstacle.allCases)
        func whatIsNotAllowedFailsWithPermissionDenied(_ obstacle: Obstacle) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.apfs)
            let folder = try directory.appending("folder")
            let file = try folder.appending("file")
            let other = try directory.appending("other")
            try await disk.createDirectory(folder)
            try await disk.createDirectory(other)
            try await disk.writeFile(file, Data("content".utf8))
            /// What can be seen of the obstacle and of the file, which a folder may hide.
            func facts() throws -> [String] {
                let status = try itemStatus(folder)
                var facts = ["\(status.st_mode)", "\(status.st_mtimespec)"]
                if itemExists(file) {
                    let status = try itemStatus(file)
                    facts += ["\(status.st_ino) \(status.st_flags) \(status.st_mtimespec)", aclText(file) ?? ""]
                }
                return facts
            }
            try await withCleanup {
                try obstacle.put(folder: folder, file: file)
                let before = try facts()
                for (operations, item) in [(obstacle.blocked.ofFile, file), (obstacle.blocked.ofFolder, folder)] {
                    for operation in operations {
                        await #expect(throws: VFSError.permissionDenied(item), "\(operation)") {
                            try await operation.perform(folder: folder, other: other)
                        }
                    }
                }
                #expect(try facts() == before)
            } cleanup: {
                try obstacle.lift(folder: folder, file: file)
            }
            #expect(
                try contents(of: directory) == ["folder": "directory", "folder/file": "content", "other": "directory"])
        }

        // MARK: - Names

        /// The system takes no path of 1,024 bytes or more. What needs the whole path fails, and what works relative
        /// to the open parent folder does not.
        @Test(.timeLimit(.minutes(1)))
        func aPathThatIsTooLongForTheSystem() async throws {
            let name = FileName(raw: Data(String(repeating: "ä", count: 100).utf8))
            var parent = try await LocalDisk_Local_Mutations.directory(.apfs)
            var long = try parent.appending(name)
            var descriptor = open(DiskFileSystem.filePath(parent), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            defer { close(descriptor) }
            try #require(descriptor != -1)
            func make(_ name: String) throws { try #require(mkdirat(descriptor, name, 0o755) == 0) }
            func exists(_ name: String) -> Bool { faccessat(descriptor, name, F_OK, AT_SYMLINK_NOFOLLOW) == 0 }
            while DiskFileSystem.filePath(long).utf8.count < 1024 {
                try make(name.display)
                let next = openat(descriptor, name.display, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                try #require(next != -1)
                close(descriptor)
                descriptor = next
                (parent, long) = (long, try long.appending(name))
            }
            try make(name.display)
            try make(name.display + "/file")
            try make("sibling")
            let file = try long.appending("file")
            let fileSystem = LocalFS()

            let tooLong = VFSError.nameInvalid(name.display)
            await #expect(throws: tooLong) { for try await _ in fileSystem.list(long) {} }
            await #expect(throws: tooLong) { _ = try await fileSystem.stat(long, followSymlinks: false) }
            await #expect(throws: tooLong) { _ = try await fileSystem.capabilities(at: long) }
            await #expect(throws: tooLong) { _ = try await fileSystem.openRead(long, offset: 0) }
            // Here the path of the parent is too long as well.
            await #expect(throws: tooLong) { try await fileSystem.createDirectory(long.appending("new")) }
            await #expect(throws: tooLong) { try await fileSystem.remove(file) }

            let entries = try await fileSystem.entries(parent)
            #expect(Set(entries.map(\.name.raw)) == [name.raw, Data("sibling".utf8)])
            #expect(entries.allSatisfy { $0.kind == .directory })

            await #expect(throws: VFSError.alreadyExists(long)) { try await fileSystem.createDirectory(long) }
            await #expect(throws: VFSError.directoryNotEmpty(long)) { try await fileSystem.remove(long) }
            #expect(exists(name.display + "/file") && !exists(name.display + "/new"))
            let other = String(repeating: "x", count: 200)
            try await fileSystem.createDirectory(parent.appending(other))
            #expect(exists(other))
            try await fileSystem.remove(parent.appending(other))
            #expect(!exists(other))
            #expect(exists("sibling"))
        }

        @Test(arguments: VolumeFormat.allCases, ["dot.", "space ", "two..dots...", "..."])
        func aNameWithATrailingDotOrSpaceKeepsItsBytes(_ format: VolumeFormat, _ text: String) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let fileSystem = LocalFS()
            let name = FileName(raw: Data(text.utf8))
            let file = try directory.appending(name)
            /// As `LocalFS` lists them and as they are on the disk, without the `._` files that exFAT adds.
            func expectNames(_ expected: [String], _ location: SourceLocation = #_sourceLocation) async throws {
                for entries in [try await fileSystem.entries(directory), try await disk.entries(directory)] {
                    let names = entries.map(\.name.raw).filter { !$0.starts(with: Data("._".utf8)) }
                    #expect(names == expected.map { Data($0.utf8) }, sourceLocation: location)
                }
            }

            let sink = try await fileSystem.openWrite(file, options: WriteOptions(mode: .create))
            try await sink.write(Data("content".utf8))
            try await sink.finish()
            try await expectNames([text])
            #expect(try await fileSystem.stat(file, followSymlinks: false).name.raw == name.raw)
            #expect(try await fileSystem.readAll(file) == Data("content".utf8))

            try await fileSystem.rename(file, to: directory.appending("plain"), overwrite: false)
            try await expectNames(["plain"])
            try await fileSystem.rename(directory.appending("plain"), to: file, overwrite: false)
            try await expectNames([text])
            try await fileSystem.remove(file)
            try await expectNames([])

            try await fileSystem.createDirectory(file)
            try await expectNames([text])
            try await fileSystem.remove(file)
            try await expectNames([])
        }

        // MARK: - Special files

        // A sparse file: `aSparseFileStaysSparse` in `LocalDisk_Local_Clone`. A FIFO on both kinds of APFS:
        // `onlyRegularFilesAreCopied` there. Rename and trash of hard links:
        // `namespaceRenameOntoAHardLinkOfTheSameFile` in `LocalDisk_Local_Mutations` and
        // `oneOfTwoHardLinksIsTrashedAndTheOtherStays` in `LocalDisk_Local_Trash`.

        /// exFAT has no hard links. The copy is a clone on APFS and byte by byte on HFS+.
        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func aCopyOfAHardLinkIsAFileOfItsOwn(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let (first, second) = (try directory.appending("first"), try directory.appending("second"))
            let copy = try directory.appending("copy")
            try await disk.writeFile(first, Data("content".utf8))
            try #require(link(DiskFileSystem.filePath(first), DiskFileSystem.filePath(second)) == 0)
            try #require(try itemStatus(first).st_nlink == 2)

            try await LocalFS().copyWithinFileSystem(first, to: copy, progress: nil)
            #expect(try itemStatus(copy).st_ino != itemStatus(first).st_ino)
            #expect(try itemStatus(copy).st_nlink == 1)
            #expect(try itemStatus(first).st_nlink == 2)
            // In place, because a new file would prove nothing.
            let handle = try FileHandle(forUpdating: URL(filePath: DiskFileSystem.filePath(copy)))
            try handle.write(contentsOf: Data("changed".utf8))
            try handle.close()
            #expect(try contents(of: directory) == ["first": "content", "second": "content", "copy": "changed"])

            try await LocalFS().remove(first)
            #expect(try await LocalFS().readAll(second) == Data("content".utf8))
            #expect(try itemStatus(second).st_nlink == 1)
            #expect(try contents(of: directory) == ["second": "content", "copy": "changed"])
        }

        /// The byte in the FIFO is still there afterwards.
        @Test(.timeLimit(.minutes(1)))
        func aFIFOOnHFSPlusIsNotRead() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.hfsPlus)
            let fifo = try directory.appending("fifo")
            try #require(mkfifo(DiskFileSystem.filePath(fifo), 0o600) == 0)
            let descriptor = open(DiskFileSystem.filePath(fifo), O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try #require(descriptor != -1)
            defer { close(descriptor) }
            var byte = UInt8(ascii: "x")
            try #require(write(descriptor, &byte, 1) == 1)

            await #expect(throws: VFSError.unsupported(operation: "copyWithinFileSystem")) {
                try await LocalFS().copyWithinFileSystem(fifo, to: directory.appending("copy"), progress: nil)
            }
            #expect(try await rawNames(in: directory) == ["fifo"])
            byte = 0
            #expect(read(descriptor, &byte, 1) == 1)
            #expect(byte == UInt8(ascii: "x"))
        }

        // MARK: - Disappearing volume

        /// Seen on macOS 27.2: the next write fails with EIO, so the error is `other("POSIX", 5)`.
        @Test(.timeLimit(.minutes(5)))
        func aVolumeThatDisappearsDuringACopyGivesTheErrorOfTheSystem() async throws {
            let source = try await LocalDisk_Local_Mutations.directory(.apfs)
            let file = try source.appending("file")
            try await writeRandom(24 << 20, to: file)
            try await DiskImage.withScratchDirectory { images in
                let image = try await DiskImage.create(.hfsPlus, in: images)
                let mountPoint = try await image.attach()
                let copy = PausedCopy(file, to: try DiskFileSystem.path(mountPoint).appending("copy"))
                defer { copy.goOn() }
                #expect(await copy.hasPaused())
                try await image.detach(force: true)
                try #require(!DiskImage.isMount(mountPoint))
                copy.goOn()
                let result = await copy.task.result
                let error = #expect(throws: VFSError.self) { try result.get() }
                switch error {
                case .connectionLost: break
                case .other("POSIX", let code, _): #expect(code != 0)
                default: Issue.record("\(String(describing: error))")
                }
            }
            let again = try source.appending("again")
            try await LocalFS().copyWithinFileSystem(file, to: again, progress: nil)
            #expect(try haveSameContent(file, again))
        }
    }
#endif
