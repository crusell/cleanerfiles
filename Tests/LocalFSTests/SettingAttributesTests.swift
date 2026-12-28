#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Files are prepared and checked with `DiskFileSystem` and direct system calls, never with `LocalFS`.
    extension LocalDisk_Local_Mutations {

        // MARK: - Tags and the locked flag

        @Test(arguments: [VolumeFormat.apfs, .exFAT], [false, true])
        func attributesTagsAndTheLockedFlagRoundTrip(_ format: VolumeFormat, _ isDirectory: Bool) async throws {
            let directory = try await Self.directory(format)
            let name = "Gr\u{F6}\u{DF}e \u{E9} 100%"
            let path = try directory.appending(name)
            if isDirectory {
                try await DiskFileSystem().createDirectory(path)
            } else {
                try await DiskFileSystem().writeFile(path, Data("x".utf8))
            }

            // exFAT reports success for locking a directory and keeps no lock, so it is refused.
            let canLock = format == .apfs || !isDirectory
            if !canLock {
                await #expect(throws: VFSError.unsupported(operation: "locked")) {
                    try await LocalFS().setAttributes(path, AttributeChanges(locked: true, tags: ["cfm"]))
                }
                #expect(try snapshot(path).tags == [])
            }

            for (tags, lock) in [(["Work", "cfm test"], true), ([], false)] {
                let locked = lock && canLock
                try await LocalFS().setAttributes(path, AttributeChanges(locked: locked, tags: tags))
                for method in ListingMethod.allCases {
                    let entries = try await LocalFS(listing: method).entries(directory)
                    let entry = try #require(entries.first { $0.name.display == name })
                    #expect((entry.backendSpecific["isLocked"] == "1") == locked)
                    let attributes = try await LocalFS().lazyAttributes(of: directory.appending(entry.name))
                    #expect(Set(attributes.tags) == Set(tags))
                }
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesOfALockedItemAreRefused(_ format: VolumeFormat) async throws {
            let path = try await attributesFile(format)
            try #require(chflags(DiskFileSystem.filePath(path), UInt32(UF_IMMUTABLE)) == 0)
            let before = try snapshot(path)
            var refused = [
                AttributeChanges(modified: stamp), AttributeChanges(created: stamp), AttributeChanges(tags: ["cfm"]),
                AttributeChanges(locked: true, tags: ["cfm"]),
            ]
            if format == .apfs { refused.append(AttributeChanges(permissions: 0o600)) }
            for changes in refused {
                await #expect(throws: VFSError.permissionDenied(path)) {
                    try await LocalFS().setAttributes(path, changes)
                }
            }
            #expect(try snapshot(path) == before)
            // Asking for the lock that is there changes nothing, so it is not refused.
            try await LocalFS().setAttributes(path, AttributeChanges(locked: true))
            #expect(try snapshot(path) == before)

            try await LocalFS().setAttributes(
                path,
                AttributeChanges(
                    modified: stamp, permissions: format == .apfs ? 0o600 : nil, locked: false, tags: ["cfm"]))
            let after = try snapshot(path)
            #expect(after.modified == [stamp.seconds, 0])
            #expect(after.tags == ["cfm"])
            #expect(after.flags & UInt32(UF_IMMUTABLE) == 0)
            if format == .apfs { #expect(after.mode & 0o7777 == 0o600) }
        }

        /// The lock is set last, so that it does not stand in the way of the other fields.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesAllTogether(_ format: VolumeFormat) async throws {
            let path = try await attributesFile(format)
            let created = Timestamp(seconds: 1_100_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
            try await LocalFS().setAttributes(
                path,
                AttributeChanges(
                    modified: stamp, created: created, permissions: format == .apfs ? 0o600 : nil, locked: true,
                    tags: ["cfm"]))
            let after = try snapshot(path)
            #expect(after.modified == [stamp.seconds, 0])
            #expect(after.created == [created.seconds, 0])
            #expect(after.tags == ["cfm"])
            #expect(after.flags & UInt32(UF_IMMUTABLE) != 0)
            if format == .apfs { #expect(after.mode & 0o7777 == 0o600) }
        }

        /// macOS writes tags only to a file that its owner may write.
        @Test(arguments: [(0o644, 0o444), (0o444, 0o644)] as [(mode_t, UInt16)])
        func attributesTagsTogetherWithTheWritePermission(_ before: mode_t, _ after: UInt16) async throws {
            let path = try await attributesFile(.apfs)
            try #require(chmod(DiskFileSystem.filePath(path), before) == 0)
            try await LocalFS().setAttributes(path, AttributeChanges(permissions: after, tags: ["cfm"]))
            let result = try snapshot(path)
            #expect(result.mode & 0o7777 == after)
            #expect(result.tags == ["cfm"])
        }

        // MARK: - Only what is asked for

        @Test(arguments: AttributeField.allCases)
        private func attributesOneFieldAloneChangesNothingElse(_ field: AttributeField) async throws {
            let path = try await attributesFile(.apfs)
            let filePath = DiskFileSystem.filePath(path)
            try #require(chflags(filePath, UInt32(UF_HIDDEN)) == 0)
            var times = [
                timespec(tv_sec: 1_200_000_000, tv_nsec: 0), timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
            ]
            try #require(utimensat(AT_FDCWD, filePath, &times, 0) == 0)
            // A virus scanner can read any new file. This one shows whether that happens here.
            let control = try await attributesFile(.apfs)
            try #require(utimensat(AT_FDCWD, DiskFileSystem.filePath(control), &times, 0) == 0)
            let before = try snapshot(path)
            try await LocalFS().setAttributes(path, field.changes)
            let isScanned = try itemStatus(control).st_atimespec.tv_sec != 1_200_000_000
            #expect(try isScanned || itemStatus(path).st_atimespec.tv_sec == 1_200_000_000)
            #expect(try snapshot(path) == field.applied(to: before))
        }

        @Test func attributesKeepTheBitsOfTheModeOnly() async throws {
            let path = try await attributesFile(.apfs)
            try await LocalFS().setAttributes(path, AttributeChanges(permissions: 0o100_640))
            #expect(try snapshot(path).mode == S_IFREG | 0o640)
        }

        /// -1 and -2 mean "now" and "leave it" to the system.
        @Test(arguments: [(-1, 0), (-2, 0), (Int32.max, 999_999_999)] as [(Int32, Int64)])
        func attributesNanosecondsOutOfRange(_ nanoseconds: Int32, _ expected: Int64) async throws {
            let path = try await attributesFile(.apfs)
            let modified = Timestamp(
                seconds: stamp.seconds, nanoseconds: nanoseconds, precision: .nanosecond, zoneKnown: true)
            try await LocalFS().setAttributes(path, AttributeChanges(modified: modified))
            #expect(try snapshot(path).modified == [stamp.seconds, expected])
        }

        @Test func attributesOfASymlinkAreThoseOfTheLink() async throws {
            let file = try await attributesFile(.apfs)
            let link = try #require(file.parent).appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: "file")
            let target = try snapshot(file)
            try await LocalFS().setAttributes(link, AttributeChanges(modified: stamp, permissions: 0o700))
            let status = try itemStatus(link)
            #expect(status.st_mode == S_IFLNK | 0o700)
            #expect(status.st_mtimespec.tv_sec == stamp.seconds)
            #expect(try snapshot(file) == target)
        }

        // MARK: - What cannot be set

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesThatCannotBeSetApplyNothing(_ format: VolumeFormat) async throws {
            let path = try await attributesFile(format)
            let before = try snapshot(path)
            var refused = [
                (AttributeChanges(modified: stamp, owner: "root"), "owner"),
                (AttributeChanges(modified: stamp, group: "wheel"), "group"),
                (AttributeChanges(owner: "root", group: "wheel", locked: true, tags: ["cfm"]), "owner"),
            ]
            if format == .exFAT {
                refused.append((AttributeChanges(permissions: 0o600), "permissions"))
                refused.append(
                    (AttributeChanges(modified: stamp, permissions: 0o600, owner: "root"), "permissions"))
            }
            for (changes, field) in refused {
                await #expect(throws: VFSError.unsupported(operation: field)) {
                    try await LocalFS().setAttributes(path, changes)
                }
            }
            #expect(try snapshot(path) == before)
        }

        /// macOS makes symlinks on exFAT too.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesTagsOfASymlinkAreNotSupported(_ format: VolumeFormat) async throws {
            let file = try await attributesFile(format)
            let link = try #require(file.parent).appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: "file")
            let target = try snapshot(file)
            let before = try snapshot(link)
            for changes in [AttributeChanges(tags: ["cfm"]), AttributeChanges(modified: stamp, tags: [])] {
                await #expect(throws: VFSError.unsupported(operation: "tags")) {
                    try await LocalFS().setAttributes(link, changes)
                }
            }
            #expect(try snapshot(link) == before)
            #expect(try snapshot(file) == target)
        }

        @Test func attributesOfAMissingItem() async throws {
            let file = try await attributesFile(.apfs)
            let missing = try #require(file.parent).appending("missing")
            await #expect(throws: VFSError.notFound(missing)) {
                try await LocalFS().setAttributes(missing, AttributeChanges(modified: stamp))
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesOnAReadOnlyVolume(_ format: VolumeFormat) async throws {
            try await DiskImage.withScratchDirectory { scratch in
                let image = try await DiskImage.create(format, in: scratch)
                let path = try DiskFileSystem.path(await image.attach()).appending("file")
                try await DiskFileSystem().writeFile(path, Data("x".utf8))
                try await image.detach()
                _ = try await image.attach(readOnly: true)
                await #expect(throws: VFSError.readOnly) {
                    try await LocalFS().setAttributes(path, AttributeChanges(modified: stamp))
                }
            }
        }

        // MARK: - The no-follow rule

        @Test(arguments: AttributeField.allCases, ListingMethod.allCases)
        private func attributesThroughASymlinkAreRefused(
            _ field: AttributeField, _ method: ListingMethod
        ) async throws {
            let swap = try await preparedSwap(.apfs)
            let link = try swap.place.appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: DiskFileSystem.filePath(swap.victim))
            let folder = try swap.victim.appending("folder")
            try await DiskFileSystem().createDirectory(folder)
            try await DiskFileSystem().writeFile(folder.appending("file"), Data("x".utf8))
            for (parent, behind) in [(link, swap.victim), (try link.appending("folder"), folder)] {
                let before = try snapshot(behind.appending("file"))
                await #expect(throws: VFSError.notADirectory(parent)) {
                    try await LocalFS(listing: method).setAttributes(parent.appending("file"), field.changes)
                }
                #expect(try snapshot(behind.appending("file")) == before)
            }
        }

        @Test(arguments: AttributeField.allCases, ListingMethod.allCases)
        private func attributesWithASwapAfterTheParentWasOpened(
            _ field: AttributeField, _ method: ListingMethod
        ) async throws {
            let swap = try await preparedSwap(.apfs)
            let path = try swap.place.appending("file")
            let original = try snapshot(path)
            let victim = try snapshot(swap.victim.appending("file"))
            try await LocalFS(listing: method, willBlock: swap.hook(at: path)).setAttributes(path, field.changes)
            #expect(swap.wasMade)
            #expect(try snapshot(swap.moved.appending("file")) == field.applied(to: original))
            #expect(try snapshot(swap.victim.appending("file")) == victim)
        }

        /// exFAT has no `/.vol`, so the tags are written by the path that the opened directory has now.
        @Test func attributesTagsFollowADirectoryThatWasMovedOnExFAT() async throws {
            let swap = try await preparedSwap(.exFAT)
            let path = try swap.place.appending("file")
            let victim = try snapshot(swap.victim.appending("file"))
            try await LocalFS(listing: .bulk, willBlock: swap.hook(at: path))
                .setAttributes(path, AttributeChanges(tags: ["cfm"]))
            #expect(swap.wasMade)
            #expect(try snapshot(swap.moved.appending("file")).tags == ["cfm"])
            #expect(try snapshot(swap.victim.appending("file")) == victim)
        }

        @Test(arguments: AttributeField.allCases, ListingMethod.allCases)
        private func attributesWithASwapBeforeTheParentIsOpened(
            _ field: AttributeField, _ method: ListingMethod
        ) async throws {
            let swap = try await preparedSwap(.apfs)
            let original = try snapshot(swap.place.appending("file"))
            let victim = try snapshot(swap.victim.appending("file"))
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: swap.place))
            await #expect(throws: VFSError.notADirectory(swap.place)) {
                try await fileSystem.setAttributes(swap.place.appending("file"), field.changes)
            }
            #expect(swap.wasMade)
            #expect(try snapshot(swap.moved.appending("file")) == original)
            #expect(try snapshot(swap.victim.appending("file")) == victim)
        }

        /// The check before and after the tags are written by path.
        @Test func attributesAPathForTagsMustLeadToTheOpenedItem() async throws {
            let file = try await attributesFile(.apfs)
            let directory = try #require(file.parent)
            let other = try directory.appending("other")
            let link = try directory.appending("link")
            try await DiskFileSystem().writeFile(other, Data("y".utf8))
            try await DiskFileSystem().createSymlink(at: link, target: "file")
            let item = try OpenItem(file, method: .bulk)
            let ownPath = leads(file, to: item)
            let otherPath = leads(other, to: item)
            let linkPath = leads(link, to: item)
            #expect(ownPath)
            #expect(!otherPath)
            #expect(!linkPath)
            let linkItem = try OpenItem(link, method: .bulk)
            let linkItself = leads(link, to: linkItem)
            #expect(!linkItself)
        }

        /// As when the item is replaced by a link after the check at the start: `/.vol` would follow it.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesTagsAreNeverWrittenThroughALink(_ format: VolumeFormat) async throws {
            let file = try await attributesFile(format)
            let link = try #require(file.parent).appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: "file")
            let target = try snapshot(file)
            let item = try OpenItem(link, method: .bulk)
            var error: VFSError?
            do { try setTags(["cfm"], item) } catch let refused as VFSError { error = refused }
            #expect(error == .unsupported(operation: "tags"))
            #expect(try snapshot(file) == target)
        }

        // MARK: - Mount points

        /// The item is on another volume than the directory that it is in.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func attributesOfAMountPoint(_ format: VolumeFormat) async throws {
            let path = try DiskFileSystem.path(#require(DiskImages.current?.mountPoints[format]))
            for tags in [["cfm"], []] {
                try await LocalFS().setAttributes(path, AttributeChanges(tags: tags))
                #expect(try snapshot(path).tags == tags)
            }
            guard format == .exFAT else { return }
            await #expect(throws: VFSError.unsupported(operation: "permissions")) {
                try await LocalFS().setAttributes(path, AttributeChanges(permissions: 0o700))
            }
        }

        // MARK: - Errors of the resource values

        @Test func attributesErrorsOfTheResourceValuesAreMapped() throws {
            let path = try VFSPath.root.appending("file")
            for (code, expected) in [(-5000, VFSError.permissionDenied(path)), (-43, .notFound(path))] {
                let error = NSError(domain: NSOSStatusErrorDomain, code: code)
                let wrapped = NSError(
                    domain: NSCocoaErrorDomain, code: 512, userInfo: [NSUnderlyingErrorKey: error])
                #expect(vfsError(error, path) == expected)
                #expect(vfsError(wrapped, path) == expected)
            }
            let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS))
            #expect(vfsError(posix, path) == .readOnly)
            let other = NSError(domain: NSOSStatusErrorDomain, code: -1)
            #expect(vfsError(other, path) == .other(domain: other.domain, code: -1, message: "resource values"))
        }
    }

    /// Earlier than any item of a test, so that APFS would move the creation date back to it.
    private let stamp = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

    private enum AttributeField: CaseIterable, Sendable {
        case modified, created, permissions, locked, tags

        var changes: AttributeChanges {
            switch self {
            case .modified: AttributeChanges(modified: stamp)
            case .created: AttributeChanges(created: stamp)
            case .permissions: AttributeChanges(permissions: 0o600)
            case .locked: AttributeChanges(locked: true)
            case .tags: AttributeChanges(tags: ["cfm"])
            }
        }

        func applied(to before: Snapshot) -> Snapshot {
            var after = before
            switch self {
            case .modified: after.modified = [stamp.seconds, 0]
            case .created: after.created = [stamp.seconds, 0]
            case .permissions: after.mode = before.mode & S_IFMT | 0o600
            case .locked: after.flags |= UInt32(UF_IMMUTABLE)
            case .tags: after.tags = ["cfm"]
            }
            return after
        }
    }

    /// What `setAttributes` can change, of the item itself.
    private struct Snapshot: Equatable {
        var modified, created: [Int64]
        var mode: mode_t
        var flags: UInt32
        var tags: [String]
    }

    private func snapshot(_ path: VFSPath) throws -> Snapshot {
        let status = try itemStatus(path)
        // The URL follows a symlink, and a link has no tags.
        let tags =
            status.st_mode & S_IFMT == S_IFLNK
            ? nil : try URL(filePath: DiskFileSystem.filePath(path)).resourceValues(forKeys: [.tagNamesKey]).tagNames
        func time(_ time: timespec) -> [Int64] { [Int64(time.tv_sec), Int64(time.tv_nsec)] }
        return Snapshot(
            modified: time(status.st_mtimespec), created: time(status.st_birthtimespec), mode: status.st_mode,
            flags: status.st_flags, tags: tags ?? [])
    }

    /// A new file with the name `file` in a directory of its own.
    private func attributesFile(_ format: VolumeFormat) async throws -> VFSPath {
        let path = try await LocalDisk_Local_Mutations.directory(format).appending("file")
        try await DiskFileSystem().writeFile(path, Data("x".utf8))
        return path
    }

    /// With a file of the same name in `place` and in `victim`.
    private func preparedSwap(_ format: VolumeFormat) async throws -> DirectorySwap {
        let swap = try await DirectorySwap(in: LocalDisk_Local_Mutations.directory(format))
        for parent in [swap.place, swap.victim] {
            try await DiskFileSystem().writeFile(parent.appending("file"), Data("x".utf8))
        }
        return swap
    }
#endif
