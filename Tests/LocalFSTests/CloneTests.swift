#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Files are prepared and checked with `DiskFileSystem` and direct system calls, never with `LocalFS`. One test at a
    /// time, because they measure the free space of the shared images, and each removes its files, because the images
    /// are small.
    @Suite(
        .serialized, .tags(.localDisk, .local), DiskImageTrait([.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT]))
    struct LocalDisk_Local_Clone {
        private let disk = DiskFileSystem()

        // MARK: - Clone or bytes

        @Test func withinAnAPFSVolumeTheCopyIsAClone() async throws {
            try await withDirectories(.apfs, .apfs) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(32 << 20, to: file)
                let before = try freeSpace(target)
                let progress = Recorder<UInt64>()
                try await LocalFS().copyWithinFileSystem(file, to: copy) { progress.append($0) }
                #expect(abs(before - (try freeSpace(target))) < 1 << 20)
                #expect(progress.values.isEmpty)
                #expect(try mayShareContent(file) && mayShareContent(copy))
                try expectIndependentCopies(file, copy)
            }
        }

        @Test func toAnotherVolumeTheBytesAreCopied() async throws {
            try await expectByteCopy(of: 32 << 20, from: .apfs, to: .apfsCaseSensitive)
        }

        @Test(arguments: [VolumeFormat.hfsPlus, .exFAT])
        func withinAVolumeWithoutClonesTheBytesAreCopied(_ format: VolumeFormat) async throws {
            try await expectByteCopy(of: 16 << 20, from: format, to: format)
        }

        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT])
        func anEmptyFileIsCopied(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                try await disk.writeFile(file, Data())
                try await LocalFS().copyWithinFileSystem(file, to: target.appending("copy"), progress: nil)
                #expect(try contents(of: target) == ["copy": ""])
            }
        }

        /// The hole takes no space in the copy either.
        @Test func aSparseFileStaysSparse() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                let size: off_t = 16 << 20
                try await disk.writeFile(file, Data("start".utf8))
                try #require(truncate(DiskFileSystem.filePath(file), size) == 0)
                try #require(try itemStatus(file).st_blocks * 512 < 1 << 20)
                let progress = Recorder<UInt64>()
                try await LocalFS().copyWithinFileSystem(file, to: copy) { progress.append($0) }
                #expect(try itemStatus(copy).st_blocks * 512 < 1 << 20)
                // The hole is not counted, so the caller cannot wait for the size.
                #expect(progress.values.allSatisfy { $0 < UInt64(size) })
                #expect(try haveSameContent(file, copy))
            }
        }

        // MARK: - Cancel and pause

        /// The first progress call blocks until the task is cancelled.
        @Test(.timeLimit(.minutes(1)))
        func aCancelledCopyLeavesNoFile() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                try await writeRandom(16 << 20, to: file)
                let copy = PausedCopy(file, to: try target.appending("copy"))
                #expect(await copy.hasPaused())
                let start = ContinuousClock.now
                copy.task.cancel()
                copy.goOn()
                let result = await copy.task.result
                #expect(start.duration(to: .now) < .seconds(1))
                #expect(throws: VFSError.cancelled) { try result.get() }
                #expect(copy.progress.values.count == 1)
                #expect(try rawNames(in: target) == [])
            }
        }

        @Test(.timeLimit(.minutes(1)), arguments: [VolumeFormat.apfs, .apfsCaseSensitive])
        func aCopyInACancelledTaskIsNotMade(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await disk.writeFile(file, Data("x".utf8))
                let task = Task {
                    while !Task.isCancelled { await Task.yield() }
                    try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                }
                task.cancel()
                let result = await task.result
                #expect(throws: VFSError.cancelled) { try result.get() }
                #expect(try rawNames(in: target) == [])
            }
        }

        /// Another program can replace the unfinished file, and that item is not the copy's to remove.
        @Test(.timeLimit(.minutes(1)))
        func aCancelledCopyKeepsAFileThatTookItsPlace() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                try await writeRandom(4 << 20, to: file)
                let copy = PausedCopy(file, to: try target.appending("copy"))
                #expect(await copy.hasPaused())
                try await disk.writeFile(target.appending("other"), Data("other".utf8))
                try move(target.appending("other"), to: target.appending("copy"))
                copy.task.cancel()
                copy.goOn()
                let result = await copy.task.result
                #expect(throws: VFSError.cancelled) { try result.get() }
                #expect(try contents(of: target) == ["copy": "other"])
            }
        }

        /// Nor is it the copy's to change, and there is no copy to report.
        @Test(.timeLimit(.minutes(1)))
        func aFinishedCopyLeavesAFileThatTookItsPlaceAsItIs() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                let target = try target.appending("copy")
                try await writeRandom(4 << 20, to: file)
                let copy = PausedCopy(file, to: target)
                #expect(await copy.hasPaused())
                try #require(unlink(DiskFileSystem.filePath(target)) == 0)
                try await disk.writeFile(target, Data("other".utf8))
                try #require(chflags(DiskFileSystem.filePath(target), UInt32(UF_IMMUTABLE)) == 0)
                let before = try itemStatus(target)
                copy.goOn()
                let result = await copy.task.result
                #expect(throws: VFSError.notFound(target)) { try result.get() }
                #expect(try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(target))) == Data("other".utf8))
                let after = try itemStatus(target)
                #expect(after.st_ino == before.st_ino)
                #expect(after.st_flags & UInt32(UF_IMMUTABLE) != 0)
                #expect(after.st_birthtimespec.tv_nsec == before.st_birthtimespec.tv_nsec)
            }
        }

        @Test(.timeLimit(.minutes(1)))
        func aCopyWaitsWhileItsProgressCallBlocks() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                try await writeRandom(16 << 20, to: file)
                let copy = PausedCopy(file, to: try target.appending("copy"))
                #expect(await copy.hasPaused())
                try await Task.sleep(for: .milliseconds(200))
                #expect(copy.progress.values.count == 1)
                #expect(copy.progress.values.allSatisfy { $0 < 16 << 20 })
                copy.goOn()
                try await copy.task.value
                #expect(copy.progress.values.last == 16 << 20)
                #expect(try haveSameContent(file, target.appending("copy")))
            }
        }

        // MARK: - What is kept

        /// The names as they are stored, so that the test does not depend on the way in which tags are read.
        private static let tagsAttribute = "com.apple.metadata:_kMDItemUserTags"

        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT])
        func extendedAttributesTagsAndDatesAreKept(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(100_000, to: file)
                let tags = try PropertyListSerialization.data(
                    fromPropertyList: ["Work\n0", "cfm test\n6"], format: .binary, options: 0)
                let attributes = [
                    "org.crusell.cfm-test": Data("value".utf8), "org.crusell.cfm-empty": Data(),
                    Self.tagsAttribute: tags, XATTR_RESOURCEFORK_NAME: resourceFork,
                ]
                for (name, value) in attributes { try setAttribute(name, value, on: file) }
                try setDates(created: 1_000_000_000, modified: 1_100_000_000, on: file)
                try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_HIDDEN)) == 0)
                for (name, value) in attributes { try #require(attribute(name, of: file) == value) }
                let before = try itemStatus(file)
                try #require(before.st_birthtimespec.tv_sec == 1_000_000_000)
                try #require(before.st_mtimespec.tv_sec == 1_100_000_000)
                try #require(before.st_flags & UInt32(UF_HIDDEN) != 0)

                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                for (name, value) in attributes { #expect(attribute(name, of: copy) == value, "\(name)") }
                let url = URL(filePath: DiskFileSystem.filePath(copy))
                #expect(try url.resourceValues(forKeys: [.tagNamesKey]).tagNames == ["Work", "cfm test"])
                let after = try itemStatus(copy)
                #expect(after.st_birthtimespec.tv_sec == 1_000_000_000)
                #expect(after.st_mtimespec.tv_sec == 1_100_000_000)
                #expect(after.st_flags & UInt32(UF_HIDDEN) != 0)
                #expect(try haveSameContent(file, copy))
            }
        }

        /// As a downloaded file can have it. APFS moves the creation date back to an earlier modification date.
        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT])
        func aCreationDateAfterTheModificationDateIsKept(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await disk.writeFile(file, Data("x".utf8))
                try setDates(created: 1_200_000_000, modified: 1_100_000_000, on: file)
                try #require(try itemStatus(file).st_birthtimespec.tv_sec == 1_200_000_000)
                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                #expect(try itemStatus(copy).st_birthtimespec.tv_sec == 1_200_000_000)
                #expect(try itemStatus(copy).st_mtimespec.tv_sec == 1_100_000_000)
            }
        }

        /// exFAT has neither.
        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT])
        func theACLAndTheModeAreKept(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(100_000, to: file)
                try #require(chmod(DiskFileSystem.filePath(file), 0o640) == 0)
                try setACL(on: file)
                let acl = try #require(aclText(file))
                try #require(try itemStatus(file).st_mode & 0o7777 == 0o640)

                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                #expect(try haveSameContent(file, copy))
                #expect(aclText(copy) == (format == .exFAT ? nil : acl))
                #expect(try (itemStatus(copy).st_mode & 0o7777 == 0o640) == (format != .exFAT))
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus])
        func setUserIDAndSetGroupIDAreDropped(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await disk.writeFile(file, Data("x".utf8))
                // Only a member of the file's group may set the bit.
                try #require(chown(DiskFileSystem.filePath(file), uid_t.max, getgid()) == 0)
                try #require(chmod(DiskFileSystem.filePath(file), 0o6755) == 0)
                try #require(try itemStatus(file).st_mode & 0o7777 == 0o6755)
                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                #expect(try itemStatus(copy).st_mode & 0o7777 == 0o755)
                #expect(try itemStatus(file).st_mode & 0o7777 == 0o6755)
            }
        }

        /// The engine renames the copy, which a lock would prevent.
        @Test(
            arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT], [UF_IMMUTABLE, UF_APPEND])
        func theCopyOfALockedFileIsNotLocked(_ format: VolumeFormat, _ lock: Int32) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(100_000, to: file)
                let flags = UInt32(lock | UF_HIDDEN)
                try #require(chflags(DiskFileSystem.filePath(file), flags) == 0)
                try #require(try itemStatus(file).st_flags & flags == flags)
                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                // exFAT refuses all of the flags when it does not know one.
                let isHidden = format != .exFAT || lock != UF_APPEND
                #expect(try itemStatus(copy).st_flags & flags == (isHidden ? UInt32(UF_HIDDEN) : 0))
                #expect(try itemStatus(file).st_flags & flags == flags)
                #expect(try haveSameContent(file, copy))
                try move(copy, to: target.appending("renamed"))
                #expect(try itemStatus(target.appending("renamed")).st_size == 100_000)
            }
        }

        /// The two ways of the system to store a compressed file. The program `ditto --hfsCompression` no longer
        /// compresses anything (macOS 27.2).
        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT], [500, 200_000])
        func aCompressedFileIsCopied(_ format: VolumeFormat, _ size: Int) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let plain = try source.appending("plain")
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(size, to: plain)
                try await disk.writeFile(file, Data())
                try compress(try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(plain))), into: file)
                try #require(try itemStatus(file).st_flags & UInt32(UF_COMPRESSED) != 0)
                try #require(try haveSameContent(plain, file))

                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                #expect(try haveSameContent(plain, copy))
                #expect(try itemStatus(copy).st_size == size)
                #expect(try (itemStatus(copy).st_flags & UInt32(UF_COMPRESSED) != 0) == (format != .exFAT))
            }
        }

        /// A byte copy stays quarantined, but the system writes the time of the copy and no program into the attribute.
        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive, .hfsPlus, .exFAT])
        func aQuarantinedFileIsCopied(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                let quarantine = "0083;65000000;CFM;01234567-89AB-CDEF-0123-456789ABCDEF"
                try await writeRandom(100_000, to: file)
                try setAttribute("com.apple.quarantine", Data(quarantine.utf8), on: file)
                try #require(attribute("com.apple.quarantine", of: file) == Data(quarantine.utf8))
                try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                #expect(try haveSameContent(file, copy))
                let copied = String(decoding: try #require(attribute("com.apple.quarantine", of: copy)), as: UTF8.self)
                if format == .apfs {
                    #expect(copied == quarantine)
                } else {
                    let fields = copied.split(separator: ";", omittingEmptySubsequences: false)
                    #expect(fields.first == "0083")
                    #expect(fields.last == "01234567-89AB-CDEF-0123-456789ABCDEF")
                }
            }
        }

        // MARK: - Errors

        @Test(arguments: [VolumeFormat.apfs, .apfsCaseSensitive])
        func anExistingTargetIsNotReplaced(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let file = try source.appending("file")
                try await disk.writeFile(file, Data("new".utf8))
                try await disk.writeFile(target.appending("target"), Data("old".utf8))
                try await disk.createDirectory(target.appending("folder"))
                try await disk.createSymlink(at: target.appending("dangling"), target: "nowhere")
                let before = try contents(of: target)
                for name in ["target", "folder", "dangling"] {
                    let path = try target.appending(name)
                    await #expect(throws: VFSError.alreadyExists(path)) {
                        try await LocalFS().copyWithinFileSystem(file, to: path, progress: nil)
                    }
                }
                #expect(try contents(of: target) == before)
                #expect(try contents(of: source) == ["file": "new"])
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func aCopyOntoItselfIsRefused(_ format: VolumeFormat) async throws {
            try await withDirectories(format, format) { source, _ in
                let file = try source.appending("file")
                try await disk.writeFile(file, Data("x".utf8))
                await #expect(throws: VFSError.alreadyExists(file)) {
                    try await LocalFS().copyWithinFileSystem(file, to: file, progress: nil)
                }
                #expect(try contents(of: source) == ["file": "x"])
            }
        }

        @Test func aMissingItemOrParent() async throws {
            try await withDirectories(.apfs, .apfsCaseSensitive) { source, target in
                let file = try source.appending("file")
                let missing = try source.appending("missing")
                let copy = try target.appending("copy")
                try await disk.writeFile(file, Data("x".utf8))
                let parent = try target.appending("missing")
                for (from, to, error) in [
                    (missing, copy, VFSError.notFound(missing)),
                    (file, try parent.appending("copy"), .notFound(parent)),
                    (.root, copy, .permissionDenied(.root)), (file, .root, .permissionDenied(.root)),
                ] {
                    await #expect(throws: error) {
                        try await LocalFS().copyWithinFileSystem(from, to: to, progress: nil)
                    }
                }
                #expect(try rawNames(in: target) == [])
            }
        }

        @Test func aFileThatMayNotBeReadNamesTheSource() async throws {
            try await withDirectories(.apfs, .apfs) { source, target in
                let file = try source.appending("file")
                try await disk.writeFile(file, Data("x".utf8))
                try #require(chmod(DiskFileSystem.filePath(file), 0) == 0)
                await #expect(throws: VFSError.permissionDenied(file)) {
                    try await LocalFS().copyWithinFileSystem(file, to: target.appending("copy"), progress: nil)
                }
                #expect(try rawNames(in: target) == [])
            }
        }

        /// Without a hang: reading the FIFO would wait for a writer.
        @Test(.timeLimit(.minutes(1)), arguments: [VolumeFormat.apfs, .apfsCaseSensitive])
        func onlyRegularFilesAreCopied(_ format: VolumeFormat) async throws {
            try await withDirectories(.apfs, format) { source, target in
                let folder = try source.appending("folder")
                let link = try source.appending("link")
                let fifo = try source.appending("fifo")
                try await disk.createDirectory(folder)
                try await disk.writeFile(source.appending("file"), Data("x".utf8))
                try await disk.createSymlink(at: link, target: "file")
                try #require(mkfifo(DiskFileSystem.filePath(fifo), 0o600) == 0)
                for (path, error) in [
                    (folder, VFSError.isADirectory(folder)),
                    (link, .unsupported(operation: "copyWithinFileSystem")),
                    (fifo, .unsupported(operation: "copyWithinFileSystem")),
                ] {
                    await #expect(throws: error) {
                        try await LocalFS().copyWithinFileSystem(path, to: target.appending("copy"), progress: nil)
                    }
                }
                #expect(try rawNames(in: target) == [])
            }
        }

        /// On an image of its own, because it takes all of the space.
        @Test func aFullVolumeKeepsNoPartOfTheCopy() async throws {
            try await DiskImage.withScratchDirectory { images in
                let mountPoint = try await DiskImage.create(.hfsPlus, in: images).attach()
                let directory = try DiskFileSystem.path(mountPoint).appending("directory")
                try await disk.createDirectory(directory)
                let file = try directory.appending("file")
                try await writeRandom(40 << 20, to: file)
                await #expect(throws: VFSError.insufficientSpace) {
                    try await LocalFS().copyWithinFileSystem(file, to: directory.appending("copy"), progress: nil)
                }
                #expect(try rawNames(in: directory) == ["file"])
            }
        }

        /// exFAT takes only a valid resource fork, and a copy never loses an attribute silently.
        @Test func anExtendedAttributeThatTheVolumeRefusesFailsTheCopy() async throws {
            try await withDirectories(.apfs, .exFAT) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(100_000, to: file)
                try setAttribute("org.crusell.cfm-test", Data("value".utf8), on: file)
                try setAttribute(XATTR_RESOURCEFORK_NAME, Data("not a resource fork".utf8), on: file)
                let error = await #expect(throws: VFSError.self) {
                    try await LocalFS().copyWithinFileSystem(file, to: copy, progress: nil)
                }
                guard case .other("POSIX", Int(EINVAL), _) = error else {
                    Issue.record("\(String(describing: error))")
                    return
                }
                #expect(try rawNames(in: target) == [])
            }
        }

        // MARK: - The no-follow rule

        /// Which of the two parents is swapped, and whether the copy is a clone.
        enum Side: CaseIterable, Sendable { case source, target }
        enum Route: CaseIterable, Sendable {
            case clone, bytes

            var target: VolumeFormat { self == .clone ? .apfs : .apfsCaseSensitive }
        }

        /// The other item is in `other`, which nobody swaps. A copy would succeed in `place` and in `victim`.
        private func withSwap(
            _ side: Side, _ route: Route,
            _ body: (_ swap: DirectorySwap, _ other: VFSPath, _ from: VFSPath, _ to: VFSPath) async throws -> Void
        ) async throws {
            try await withDirectories(.apfs, route.target) { source, target in
                let (swapped, other) = side == .source ? (source, target) : (target, source)
                let swap = try await DirectorySwap(in: swapped)
                if side == .source {
                    try await disk.writeFile(swap.place.appending("file"), Data("original".utf8))
                    try await disk.writeFile(swap.victim.appending("file"), Data("victim".utf8))
                    try await body(swap, other, swap.place.appending("file"), other.appending("copy"))
                } else {
                    try await disk.writeFile(other.appending("file"), Data("original".utf8))
                    try await body(swap, other, other.appending("file"), swap.place.appending("copy"))
                }
            }
        }

        @Test(arguments: Side.allCases, Route.allCases)
        func aSymlinkInThePathIsRefused(_ side: Side, _ route: Route) async throws {
            try await withSwap(side, route) { swap, other, from, to in
                let link = try swap.place.appending("link")
                try await disk.createSymlink(at: link, target: DiskFileSystem.filePath(swap.victim))
                try await disk.createDirectory(swap.victim.appending("folder"))
                try await disk.writeFile(swap.victim.appending("folder").appending("file"), Data("victim".utf8))
                let before = (try swap.victimContents(), try contents(of: other))
                for parent in [link, try link.appending("folder")] {
                    for method in ListingMethod.allCases {
                        await #expect(throws: VFSError.notADirectory(parent)) {
                            try await LocalFS(listing: method).copyWithinFileSystem(
                                side == .source ? parent.appending("file") : from,
                                to: side == .target ? parent.appending("copy") : to, progress: nil)
                        }
                    }
                }
                #expect(try swap.victimContents() == before.0)
                #expect(try contents(of: other) == before.1)
            }
        }

        @Test(arguments: Side.allCases, Route.allCases)
        func aSwapBeforeTheParentIsOpenedIsRefused(_ side: Side, _ route: Route) async throws {
            for method in ListingMethod.allCases {
                try await withSwap(side, route) { swap, other, from, to in
                    let before = (
                        try swap.victimContents(), try contents(of: other), try contents(of: swap.place)
                    )
                    let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: swap.place))
                    await #expect(throws: VFSError.notADirectory(swap.place)) {
                        try await fileSystem.copyWithinFileSystem(from, to: to, progress: nil)
                    }
                    #expect(swap.wasMade)
                    #expect(try swap.victimContents() == before.0)
                    #expect(try contents(of: other) == before.1)
                    #expect(try swap.movedContents() == before.2)
                }
            }
        }

        @Test(arguments: Side.allCases, Route.allCases)
        func aSwapAfterTheParentsWereOpenedHasNoEffect(_ side: Side, _ route: Route) async throws {
            for method in ListingMethod.allCases {
                try await withSwap(side, route) { swap, other, from, to in
                    let victim = try swap.victimContents()
                    let progress = Recorder<UInt64>()
                    let fileSystem = LocalFS(
                        listing: method, willBlock: swap.hook(at: side == .source ? from : to))
                    try await fileSystem.copyWithinFileSystem(from, to: to) { progress.append($0) }
                    #expect(swap.wasMade)
                    #expect(progress.values.isEmpty == (route == .clone))
                    #expect(try swap.victimContents() == victim)
                    let expected =
                        side == .source
                        ? (moved: ["file": "original"], other: ["copy": "original"])
                        : (moved: ["copy": "original"], other: ["file": "original"])
                    #expect(try swap.movedContents() == expected.moved)
                    #expect(try contents(of: other) == expected.other)
                }
            }
        }

        // MARK: - Helpers

        /// Runs `body` with a new directory on each of the two images, and removes them.
        private func withDirectories(
            _ first: VolumeFormat, _ second: VolumeFormat, _ body: (VFSPath, VFSPath) async throws -> Void
        ) async throws {
            let source = try await LocalDisk_Local_Mutations.directory(first)
            let target = try await LocalDisk_Local_Mutations.directory(second)
            try await withCleanup {
                try await body(source, target)
            } cleanup: {
                for directory in [source, target].map(DiskFileSystem.filePath) {
                    for name in try FileManager.default.subpathsOfDirectory(atPath: directory) {
                        lchflags(directory + "/" + name, 0)
                    }
                    try FileManager.default.removeItem(atPath: directory)
                }
            }
        }

        /// The copy moves its bytes, takes its size on the target volume and shares nothing with the source.
        private func expectByteCopy(of size: Int64, from: VolumeFormat, to: VolumeFormat) async throws {
            try await withDirectories(from, to) { source, target in
                let file = try source.appending("file")
                let copy = try target.appending("copy")
                try await writeRandom(Int(size), to: file)
                let before = try freeSpace(target)
                let progress = Recorder<UInt64>()
                try await LocalFS().copyWithinFileSystem(file, to: copy) { progress.append($0) }
                let taken = before - (try freeSpace(target))
                #expect(taken > size - 1 << 20 && taken < size + 1 << 20, "\(taken) bytes")
                let values = progress.values
                #expect(values.count > 1)
                #expect(zip(values, values.dropFirst()).allSatisfy { $0 < $1 })
                #expect(values.last == UInt64(size))
                #expect(try !mayShareContent(copy))
                try expectIndependentCopies(file, copy)
            }
        }

        /// Both have the same content, and changing the copy leaves the source as it was.
        private func expectIndependentCopies(_ file: VFSPath, _ copy: VFSPath) throws {
            #expect(try haveSameContent(file, copy))
            let original = try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(file)))
            let handle = try FileHandle(forUpdating: URL(filePath: DiskFileSystem.filePath(copy)))
            try handle.write(contentsOf: Data(repeating: original[0] ^ 0xFF, count: 5000))
            try handle.close()
            #expect(try !haveSameContent(file, copy))
            let now = try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(file)))
            #expect((now == original) as Bool)
        }

        private func writeRandom(_ count: Int, to path: VFSPath) async throws {
            var data = Data(count: count)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
            try await disk.writeFile(path, data)
        }

        /// Of the volume, after everything was written to it.
        private func freeSpace(_ path: VFSPath) throws -> Int64 {
            var volume = statfs()
            try #require(statfs(DiskFileSystem.filePath(path), &volume) == 0)
            let mountPoint = withUnsafeBytes(of: volume.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            try #require(sync_volume_np(mountPoint, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT) == 0)
            try #require(statfs(mountPoint, &volume) == 0)
            return Int64(volume.f_bfree) * Int64(volume.f_bsize)
        }
    }

    /// A copy whose first progress call blocks until `goOn()`.
    private struct PausedCopy {
        let progress = Recorder<UInt64>()
        let task: Task<Void, any Error>
        private let paused: AsyncStream<Void>
        private let gate = DispatchSemaphore(value: 0)

        init(_ file: VFSPath, to copy: VFSPath) {
            let (paused, continuation) = AsyncStream.makeStream(of: Void.self)
            self.paused = paused
            task = Task { [progress, gate] in
                defer { continuation.finish() }
                try await LocalFS().copyWithinFileSystem(file, to: copy) { bytes in
                    progress.append(bytes)
                    continuation.yield()
                    gate.wait()
                    gate.signal()  // the later calls do not wait
                }
            }
        }

        /// Waits for the first progress call. False when the copy ended without one.
        func hasPaused() async -> Bool { await paused.first { true } != nil }
        func goOn() { gate.signal() }
    }

    /// Every name in the directory, also the `._` files, which `contents(of:)` leaves out.
    private func rawNames(in directory: VFSPath) throws -> [String] {
        let stream = try #require(opendir(DiskFileSystem.filePath(directory)))
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            names.append(
                withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) })
        }
        return names.filter { $0 != "." && $0 != ".." }.sorted()
    }

    /// Not `==` on the data in a test, which would print all of it.
    private func haveSameContent(_ first: VFSPath, _ second: VFSPath) throws -> Bool {
        let data = try [first, second].map { try Data(contentsOf: URL(filePath: DiskFileSystem.filePath($0))) }
        return data[0] == data[1]
    }

    /// HFS+ and exFAT, which have no clones, give no value.
    private func mayShareContent(_ path: VFSPath) throws -> Bool {
        let values = try URL(filePath: DiskFileSystem.filePath(path)).resourceValues(
            forKeys: [.mayShareFileContentKey])
        return values.mayShareFileContent ?? false
    }

    private func move(_ from: VFSPath, to: VFSPath) throws {
        try #require(rename(DiskFileSystem.filePath(from), DiskFileSystem.filePath(to)) == 0)
    }

    private func setAttribute(_ name: String, _ value: Data, on path: VFSPath) throws {
        let result = value.withUnsafeBytes {
            setxattr(DiskFileSystem.filePath(path), name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        try #require(result == 0, "\(name): \(errno)")
    }

    private func attribute(_ name: String, of path: VFSPath) -> Data? {
        let file = DiskFileSystem.filePath(path)
        let size = getxattr(file, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { return nil }
        var value = Data(count: size)
        let read = value.withUnsafeMutableBytes { getxattr(file, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        return read == size ? value : nil
    }

    /// The smallest valid one, which has no resources: the header, and a map with an empty list of types.
    private var resourceFork: Data {
        func bytes(_ values: [UInt32]) -> [UInt8] {
            values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        }
        let header = bytes([256, 256, 0, 30])
        let map = header + bytes([0, 0]) + [0, 28, 0, 30, 0xFF, 0xFF]
        return Data(header + [UInt8](repeating: 0, count: 240) + map)
    }

    private func setDates(created: Int, modified: Int, on path: VFSPath) throws {
        let file = DiskFileSystem.filePath(path)
        let times = [timespec(tv_sec: modified, tv_nsec: 0), timespec(tv_sec: modified, tv_nsec: 0)]
        try #require(utimensat(AT_FDCWD, file, times, AT_SYMLINK_NOFOLLOW) == 0)
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        var time = timespec(tv_sec: created, tv_nsec: 0)
        try #require(setattrlist(file, &list, &time, MemoryLayout<timespec>.size, UInt32(FSOPT_NOFOLLOW)) == 0)
    }

    /// Everyone (group 12) may read.
    private func setACL(on path: VFSPath) throws {
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"
        let acl = try #require(acl_from_text(text))
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        try #require(acl_set_file(DiskFileSystem.filePath(path), ACL_TYPE_EXTENDED, acl) == 0)
    }

    private func aclText(_ path: VFSPath) -> String? {
        guard let acl = acl_get_file(DiskFileSystem.filePath(path), ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = acl_to_text(acl, nil) else { return nil }
        defer { acl_free(text) }
        return String(cString: text)
    }

    /// Makes the empty file one that the system reads as compressed: with the content in the attribute when that is
    /// small, and otherwise in blocks in the resource fork. A leading 0xFF marks a block that is stored as it is.
    private func compress(_ data: Data, into path: VFSPath) throws {
        func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value) { Data($0) } }
        let isSmall = data.count < 3000
        let kind: UInt32 = isSmall ? 3 : 4
        var header = Data("fpmc".utf8) + bytes(kind.littleEndian) + bytes(UInt64(data.count).littleEndian)
        if isSmall {
            header += [0xFF] + data
        } else {
            let blocks = stride(from: 0, to: data.count, by: 65536).map { start in
                [0xFF] + data[start..<min(start + 65536, data.count)]
            }
            var table = bytes(UInt32(blocks.count).littleEndian)
            var offset = 4 + 8 * blocks.count
            for block in blocks {
                table += bytes(UInt32(offset).littleEndian) + bytes(UInt32(block.count).littleEndian)
                offset += block.count
            }
            let content = blocks.reduce(table, +)
            var fork = Data()
            for value in [256, 260 + content.count, 4 + content.count, 50] { fork += bytes(UInt32(value).bigEndian) }
            fork += Data(count: 240) + bytes(UInt32(content.count).bigEndian) + content
            fork += Data(count: 24) + [0, 28, 0, 50, 0, 0] + Data("cmpf".utf8)
            fork += [0, 0, 0, 10, 0, 1, 0xFF, 0xFF] + Data(count: 8)
            try setAttribute(XATTR_RESOURCEFORK_NAME, fork, on: path)
        }
        let file = DiskFileSystem.filePath(path)
        let result = header.withUnsafeBytes {
            setxattr(file, "com.apple.decmpfs", $0.baseAddress, $0.count, 0, XATTR_SHOWCOMPRESSION)
        }
        try #require(result == 0)
        try #require(chflags(file, UInt32(UF_COMPRESSED)) == 0)
    }
#endif
