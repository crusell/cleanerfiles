#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Every item that is trashed is on a test image, so it goes to the Trash of that volume and never to the user's.
    /// Files are prepared and checked with `DiskFileSystem` and direct system calls, never with `LocalFS`.
    @Suite(.tags(.localDisk, .local), DiskImageTrait([.apfs, .hfsPlus, .exFAT]))
    struct LocalDisk_Local_Trash {
        private let disk = DiskFileSystem()

        // MARK: - Where the item goes

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func aTrashedItemIsGoneAndExistsAtTheReturnedPath(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("content".utf8))
            // exFAT items cannot be named by their numbers, so both ways to the system are run.
            let item = try OpenItem(file, method: .bulk)
            let byNumbers = try isNamedByNumbers(item.directory, file)
            try #require(byNumbers == (format != .exFAT))

            let trashed = try #require(try await trash(file))
            #expect(try contents(of: directory) == [:])
            #expect(try text(at: trashed) == "content")
            #expect(try isOnVolume(of: directory, trashed))
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func anItemInTheRootOfTheVolumeIsTrashed(_ format: VolumeFormat) async throws {
            let mountPoint = try #require(DiskImages.current?.mountPoints[format])
            let root = try DiskFileSystem.path(mountPoint)
            let file = try root.appending("root-\(UUID().uuidString)")
            try await disk.writeFile(file, Data("content".utf8))

            let trashed = try #require(try await trash(file))
            #expect(!exists(file))
            #expect(try text(at: trashed) == "content")
            #expect(try isOnVolume(of: root, trashed))
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func twoItemsOfOneNameBothArrive(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            var trashed: [VFSPath] = []
            for name in ["first", "second"] {
                let folder = try directory.appending(name)
                try await disk.createDirectory(folder)
                try await disk.writeFile(folder.appending("file"), Data(name.utf8))
                trashed.append(try #require(try await trash(folder.appending("file"))))
            }
            #expect(trashed[0] != trashed[1])
            #expect(try trashed.map(text) == ["first", "second"])
            #expect(try contents(of: directory) == ["first": "directory", "second": "directory"])
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func aFolderGoesWithItsContent(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let folder = try directory.appending("folder")
            try await disk.createDirectory(folder)
            try await disk.createDirectory(folder.appending("inner"))
            try await disk.writeFile(folder.appending("inner").appending("file"), Data("content".utf8))

            let trashed = try #require(try await trash(folder))
            #expect(try contents(of: directory) == [:])
            #expect(try contents(of: trashed) == ["inner": "directory", "inner/file": "content"])
            #expect(try isOnVolume(of: directory, trashed))
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func theReturnedPathBringsTheItemBack(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("content".utf8))

            let trashed = try #require(try await trash(file))
            try await LocalFS().rename(trashed, to: file, overwrite: false)
            #expect(try contents(of: directory) == ["file": "content"])
            #expect(!exists(trashed))
        }

        // MARK: - Links

        /// A URL can lead through a link to a folder, so the link is to a folder with content.
        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func aSymlinkToAFolderIsTrashedItself(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let folder = try directory.appending("folder")
            let link = try directory.appending("link")
            try await disk.createDirectory(folder)
            try await disk.writeFile(folder.appending("file"), Data("content".utf8))
            try await disk.createSymlink(at: link, target: "folder")
            try #require(try target(of: link) == "folder")

            let trashed = try #require(try await trash(link))
            #expect(try contents(of: directory) == ["folder": "directory", "folder/file": "content"])
            #expect(try target(of: trashed) == "folder")
            #expect(try isOnVolume(of: directory, trashed))
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func aDanglingSymlinkIsTrashedItself(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let link = try directory.appending("link")
            try await disk.createSymlink(at: link, target: "nowhere")
            try #require(try target(of: link) == "nowhere")
            try #require(!exists(try directory.appending("nowhere")))

            let trashed = try #require(try await trash(link))
            #expect(try contents(of: directory) == [:])
            #expect(try target(of: trashed) == "nowhere")
            #expect(try isOnVolume(of: directory, trashed))
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func oneOfTwoHardLinksIsTrashedAndTheOtherStays(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let first = try directory.appending("first")
            let second = try directory.appending("second")
            try await disk.writeFile(first, Data("content".utf8))
            try #require(link(DiskFileSystem.filePath(first), DiskFileSystem.filePath(second)) == 0)
            try #require(try itemStatus(second).st_nlink == 2)

            let trashed = try #require(try await trash(second))
            #expect(try contents(of: directory) == ["first": "content"])
            #expect(try text(at: trashed) == "content")
        }

        // MARK: - Refusals

        /// A regular file in the place of the folder of the Trash, on an image of its own.
        @Test func aVolumeWithoutATrashRefusesAndKeepsTheItem() async throws {
            try await DiskImage.withScratchDirectory { images in
                let mountPoint = try await DiskImage.create(.apfs, in: images).attach()
                let root = try DiskFileSystem.path(mountPoint)
                try await disk.writeFile(root.appending(".Trashes"), Data())
                try #require(try itemStatus(root.appending(".Trashes")).st_mode & S_IFMT == S_IFREG)
                let directory = try root.appending("directory")
                try await disk.createDirectory(directory)
                let file = try directory.appending("file")
                try await disk.writeFile(file, Data("content".utf8))

                // `local-files.md` section 12: for a writable local volume `trash` is a prediction, which this volume
                // proves wrong.
                #expect(try await LocalFS().capabilities(at: directory).trash)
                await #expect(throws: VFSError.unsupported(operation: "trash")) { try await trash(file) }
                #expect(try contents(of: directory) == ["file": "content"])
            }
        }

        /// The system reports a missing permission both for the item and for the folder of the Trash, which it cannot
        /// make in a locked root. Only the second means that the volume has no Trash.
        @Test func aVolumeWhoseTrashCannotBeMadeRefusesAndKeepsTheItem() async throws {
            try await DiskImage.withScratchDirectory { images in
                let mountPoint = try await DiskImage.create(.apfs, in: images).attach()
                let directory = try DiskFileSystem.path(mountPoint).appending("directory")
                try await disk.createDirectory(directory)
                let file = try directory.appending("file")
                try await disk.writeFile(file, Data("content".utf8))
                try #require(chflags(mountPoint, UInt32(UF_IMMUTABLE)) == 0)

                try #require(chmod(DiskFileSystem.filePath(directory), 0o555) == 0)
                await #expect(throws: VFSError.permissionDenied(file)) { try await trash(file) }
                try #require(chmod(DiskFileSystem.filePath(directory), 0o755) == 0)
                await #expect(throws: VFSError.unsupported(operation: "trash")) { try await trash(file) }
                #expect(try contents(of: directory) == ["file": "content"])
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func aLockedItemStaysAndStaysLocked(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("content".utf8))
            try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_IMMUTABLE)) == 0)
            try #require(try itemStatus(file).st_flags & UInt32(UF_IMMUTABLE) != 0)

            await #expect(throws: VFSError.permissionDenied(file)) { try await trash(file) }
            #expect(try contents(of: directory) == ["file": "content"])
            #expect(try itemStatus(file).st_flags & UInt32(UF_IMMUTABLE) != 0)
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func aMissingItemIsNotFound(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let missing = try directory.appending("missing")
            await #expect(throws: VFSError.notFound(missing)) { try await trash(missing) }
        }

        /// exFAT has no permissions.
        @Test(arguments: [VolumeFormat.apfs, .hfsPlus])
        func anItemInAFolderWithoutWritePermissionStays(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("content".utf8))
            try #require(chmod(DiskFileSystem.filePath(directory), 0o555) == 0)
            defer { chmod(DiskFileSystem.filePath(directory), 0o755) }
            try #require(try itemStatus(directory).st_mode & 0o7777 == 0o555)

            await #expect(throws: VFSError.permissionDenied(file)) { try await trash(file) }
            #expect(try contents(of: directory) == ["file": "content"])
        }

        @Test func anItemOnAReadOnlyVolumeStays() async throws {
            try await DiskImage.withScratchDirectory { images in
                let image = try await DiskImage.create(.apfs, in: images)
                let writable = try await image.attach()
                try await disk.writeFile(try DiskFileSystem.path(writable).appending("file"), Data("content".utf8))
                try await image.detach()
                let root = try DiskFileSystem.path(try await image.attach(readOnly: true))
                var volume = statfs()
                try #require(statfs(DiskFileSystem.filePath(root), &volume) == 0)
                try #require(volume.f_flags & UInt32(MNT_RDONLY) != 0)

                let file = try root.appending("file")
                await #expect(throws: VFSError.readOnly) { try await trash(file) }
                #expect(try text(at: file) == "content")
            }
        }

        // MARK: - The no-follow rule

        /// The item would be trashed in `place` and in `victim`.
        private func prepareSwap(_ format: VolumeFormat) async throws -> DirectorySwap {
            let swap = try await DirectorySwap(in: try await LocalDisk_Local_Mutations.directory(format))
            try await disk.writeFile(swap.place.appending("file"), Data("original".utf8))
            try await disk.writeFile(swap.victim.appending("file"), Data("victim".utf8))
            return swap
        }

        @Test(arguments: ListingMethod.allCases)
        func aSymlinkInThePathIsRefused(_ method: ListingMethod) async throws {
            let swap = try await prepareSwap(.apfs)
            let link = try swap.place.appending("link")
            try await disk.createSymlink(at: link, target: DiskFileSystem.filePath(swap.victim))
            try #require(try target(of: link) == DiskFileSystem.filePath(swap.victim))

            await #expect(throws: VFSError.notADirectory(link)) {
                try await trash(link.appending("file"), on: LocalFS(listing: method))
            }
            #expect(try swap.victimContents() == ["file": "victim"])
        }

        @Test(arguments: ListingMethod.allCases)
        func aSwapBeforeTheParentIsOpenedIsRefused(_ method: ListingMethod) async throws {
            let swap = try await prepareSwap(.apfs)
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: swap.place))
            await #expect(throws: VFSError.notADirectory(swap.place)) {
                try await trash(swap.place.appending("file"), on: fileSystem)
            }
            #expect(swap.wasMade)
            #expect(try swap.victimContents() == ["file": "victim"])
            #expect(try swap.movedContents() == ["file": "original"])
        }

        @Test(arguments: [VolumeFormat.apfs, .hfsPlus], ListingMethod.allCases)
        func aSwapAfterTheParentWasOpenedTrashesTheItemOfTheOriginalFolder(
            _ format: VolumeFormat, _ method: ListingMethod
        ) async throws {
            let swap = try await prepareSwap(format)
            let file = try swap.place.appending("file")
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: file))

            let trashed = try #require(try await trash(file, on: fileSystem))
            #expect(swap.wasMade)
            #expect(try swap.victimContents() == ["file": "victim"])
            #expect(try swap.movedContents() == [:])
            #expect(try text(at: trashed) == "original")
            #expect(try isOnVolume(of: swap.moved, trashed))
        }

        /// exFAT holds no link, so the check that guards its way by a path is tried on its own.
        @Test func onExFATOnlyThePathOfTheOpenedItemLeadsToIt() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.exFAT)
            let file = try directory.appending("file")
            let other = try directory.appending("other")
            try await disk.writeFile(file, Data("original".utf8))
            try await disk.writeFile(other, Data("victim".utf8))

            let item = try OpenItem(file, method: .bulk)
            let toItself = leads(file, to: item, allowingSymlink: true)
            let toAnother = leads(other, to: item, allowingSymlink: true)
            let toNothing = leads(try directory.appending("missing"), to: item, allowingSymlink: true)
            #expect(toItself)
            #expect(!toAnother)
            #expect(!toNothing)
        }

        /// The path is asked for once the folder is open, so it is where the folder is then.
        @Test func onExFATAFolderThatWasMovedOnceItIsOpenIsFollowed() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.exFAT)
            let place = try directory.appending("place")
            let moved = try directory.appending("moved")
            let file = try place.appending("file")
            try await disk.createDirectory(place)
            try await disk.writeFile(file, Data("original".utf8))
            let fileSystem = LocalFS(
                listing: .bulk,
                willBlock: { path in
                    guard path == file else { return }
                    let (from, to) = (DiskFileSystem.filePath(place), DiskFileSystem.filePath(moved))
                    #expect(rename(from, to) == 0)
                    #expect(mkdir(from, 0o755) == 0)
                    #expect(FileManager.default.createFile(atPath: from + "/file", contents: Data("victim".utf8)))
                })

            let trashed = try #require(try await trash(file, on: fileSystem))
            #expect(try contents(of: place) == ["file": "victim"])
            #expect(try contents(of: moved) == [:])
            #expect(try text(at: trashed) == "original")
        }

        // MARK: - Coordination

        @Test func oneAccessIsAskedForAndItsGrantedPathIsUsed() async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(.apfs)
            let requested = try directory.appending("requested")
            let granted = try directory.appending("granted")
            try await disk.writeFile(requested, Data("requested".utf8))
            try await disk.writeFile(granted, Data("granted".utf8))
            // The granted item is the one that goes.
            try requireOnAnImage(granted)
            let accesses = Recorder<FileCoordination.Access>()
            let coordination = FileCoordination(
                isNeeded: { _ in true },
                coordinate: { access, accessor in
                    accesses.append(access)
                    try accessor(.delete(granted))
                })

            let fileSystem = LocalFS(listing: .bulk, coordination: coordination)
            let trashed = try #require(try await trash(requested, on: fileSystem))
            #expect(accesses.values == [.delete(requested)])
            #expect(try contents(of: directory) == ["requested": "requested"])
            #expect(try text(at: trashed) == "granted")
        }

        @Test(.timeLimit(.minutes(1)), arguments: [VolumeFormat.apfs, .hfsPlus, .exFAT])
        func theSystemCoordinates(_ format: VolumeFormat) async throws {
            let directory = try await LocalDisk_Local_Mutations.directory(format)
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data("content".utf8))
            let system = LocalFS(
                listing: .bulk,
                coordination: FileCoordination(
                    isNeeded: { _ in true }, coordinate: FileCoordination.system.coordinate))

            let trashed = try #require(try await trash(file, on: system))
            #expect(try contents(of: directory) == [:])
            #expect(try text(at: trashed) == "content")
        }

        // MARK: - Helpers

        /// The only call of `trash` in this suite.
        private func trash(_ path: VFSPath, on fileSystem: LocalFS = LocalFS()) async throws -> VFSPath? {
            try requireOnAnImage(path)
            return try await fileSystem.trash(path)
        }

        /// An item of the startup volume would go to the user's own Trash. For an item that does not exist, the folder
        /// answers.
        private func requireOnAnImage(_ path: VFSPath) throws {
            var home = stat()
            try #require(lstat(NSHomeDirectory(), &home) == 0)
            var item = stat()
            if lstat(DiskFileSystem.filePath(path), &item) != 0 {
                try #require(errno == ENOENT)
                try #require(lstat(DiskFileSystem.filePath(try #require(path.parent)), &item) == 0)
            }
            try #require(item.st_dev != home.st_dev)
            try #require(DiskFileSystem.filePath(path).contains("/cfm-images-"))
        }

        /// Not below `/.vol`, and on the volume that holds `other`.
        private func isOnVolume(of other: VFSPath, _ path: VFSPath) throws -> Bool {
            let isByNumbers = path.components.first?.raw == Data(".vol".utf8)
            return try !isByNumbers && itemStatus(path).st_dev == itemStatus(other).st_dev
        }

        private func exists(_ path: VFSPath) -> Bool {
            var status = stat()
            return lstat(DiskFileSystem.filePath(path), &status) == 0
        }

        private func text(at path: VFSPath) throws -> String {
            String(decoding: try Data(contentsOf: URL(filePath: DiskFileSystem.filePath(path))), as: UTF8.self)
        }

        private func target(of link: VFSPath) throws -> String {
            try FileManager.default.destinationOfSymbolicLink(atPath: DiskFileSystem.filePath(link))
        }
    }
#endif
