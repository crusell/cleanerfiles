#if canImport(Darwin)
    import Darwin
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// What the volumes hold is read back with `readdir` and `lstat`, never with `LocalFS`.
    @Suite(.tags(.localDisk, .local), .serialized, DiskImageTrait(VolumeFormat.allCases))
    struct LocalDisk_Local_Listing {
        private let disk = DiskFileSystem()

        @Test(arguments: VolumeFormat.allCases, ListingMethod.allCases)
        func everyFieldOfEveryEntry(_ format: VolumeFormat, _ method: ListingMethod) async throws {
            struct Item {
                var kind = Entry.Kind.file
                var size: UInt64?
                var target: String?
                var isHidden = false
                var backendSpecific: [String: String] = [:]
            }
            var items = [
                "file.txt": Item(size: 5), "empty": Item(size: 0), ".dot": Item(size: 1, isHidden: true),
                "flagged": Item(size: 2, isHidden: true),
                "locked": Item(size: 3, backendSpecific: ["isLocked": "1"]), "folder": Item(kind: .directory),
                "Thing.app": Item(kind: .directory, backendSpecific: ["isPackage": "1"]),
                "bundle": Item(kind: .directory, backendSpecific: ["isPackage": "1"]),
                "not.a-package": Item(kind: .directory),
            ]
            if format != .exFAT {
                items["link"] = Item(kind: .symlink, target: "file.txt")
                items["dangling"] = Item(kind: .symlink, target: "no/such\u{e9}")
            }

            let directory = try await makeDirectory("fields-\(method)", on: format)
            for (name, item) in items {
                let path = try directory.appending(name)
                switch item.kind {
                case .directory: try await disk.createDirectory(path)
                case .symlink: try await disk.createSymlink(at: path, target: try #require(item.target))
                default: try await disk.writeFile(path, Data(count: Int(item.size ?? 0)))
                }
            }
            let file = DiskFileSystem.filePath(try directory.appending("file.txt"))
            // exFAT keeps an extended attribute in a file of its own, whose name starts with "._".
            try #require(setxattr(file, "org.crusell.cleanerfiles.test", "x", 1, 0, 0) == 0)
            try FileManager.default.setAttributes(
                [.creationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: file)
            let time = timespec(tv_sec: 1_600_000_000, tv_nsec: 123_456_789)
            try #require(utimensat(AT_FDCWD, file, [time, time], 0) == 0)
            var finderInfo = [UInt8](repeating: 0, count: 32)
            finderInfo[8] = 0x20  // the bundle bit
            let bundle = DiskFileSystem.filePath(try directory.appending("bundle"))
            try #require(setxattr(bundle, XATTR_FINDERINFO_NAME, finderInfo, finderInfo.count, 0, 0) == 0)
            let flagged = DiskFileSystem.filePath(try directory.appending("flagged"))
            let locked = DiskFileSystem.filePath(try directory.appending("locked"))
            defer {
                chflags(flagged, 0)
                chflags(locked, 0)
            }
            try #require(chflags(flagged, UInt32(UF_HIDDEN)) == 0)
            try #require(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)

            if method == .bulk {
                // Otherwise LocalFS would use the portable lister, and this case would prove nothing about bulk.
                #expect(try listInBulk(directory, willBlock: { _ in }, isStopped: { false }, deliver: { _ in }))
            }
            let fileSystem = LocalFS(listing: method)
            let entries = try await fileSystem.entries(directory)
            try await expectNamesOfReaddir(entries, in: directory)
            #expect(!entries.contains { isAppleDouble($0) && !$0.isHidden })
            let listed = entries.filter { !isAppleDouble($0) }
            #expect(Set(listed.map(\.name.display)) == Set(items.keys))

            let isPrecise = format == .apfs || format == .apfsCaseSensitive
            func timestamp(_ time: timespec) -> Timestamp {
                Timestamp(
                    seconds: Int64(time.tv_sec), nanoseconds: isPrecise ? Int32(time.tv_nsec) : 0,
                    precision: isPrecise ? .nanosecond : .second, zoneKnown: true)
            }
            for entry in listed {
                let item = try #require(items[entry.name.display])
                let path = try directory.appending(entry.name)
                let status = try status(path)
                let owners = try FileManager.default.attributesOfItem(atPath: DiskFileSystem.filePath(path))
                let permissions = POSIXPermissions(
                    mode: status.st_mode & 0o7777, owner: owners[.ownerAccountName] as? String,
                    group: owners[.groupOwnerAccountName] as? String)
                let expected = Entry(
                    name: entry.name, kind: item.kind, size: item.size, modified: timestamp(status.st_mtimespec),
                    created: timestamp(status.st_birthtimespec), permissions: format == .exFAT ? nil : permissions,
                    symlinkTarget: item.target, isHidden: item.isHidden, backendSpecific: item.backendSpecific)
                #expect(entry == expected)
                #expect(try await fileSystem.stat(path, followSymlinks: false) == expected)
            }
            let dated = try #require(listed.first { $0.name.display == "file.txt" })
            #expect(dated.modified == timestamp(time))
            #expect(dated.created == timestamp(timespec(tv_sec: 1_500_000_000, tv_nsec: 0)))
        }

        @Test(arguments: VolumeFormat.allCases)
        func capabilitiesDifferPerVolume(_ format: VolumeFormat) async throws {
            let capabilities = try await LocalFS().capabilities(at: try volume(format))
            #expect(capabilities.caseSensitive == (format == .apfsCaseSensitive))
            #expect(capabilities.posixPermissions == (format != .exFAT))
            #expect(capabilities.symlinks == (format != .exFAT))
            #expect(!capabilities.readOnly)
            #expect(capabilities.trash)
        }

        /// Privacy protection can refuse to say anything about an item; a folder above it then tells the volume.
        @Test func anItemThatCannotBeAskedIsOnTheVolumeOfItsFolder() throws {
            let volume = try volume(.apfs)
            #expect(volumeIsExternal(volume))
            #expect(volumeIsExternal(try volume.appending("missing").appending("item")))
        }

        @Test func aReadOnlyVolumeHasNoTrash() async throws {
            try await DiskImage.withScratchDirectory { directory in
                let mountPoint = try await DiskImage.create(.apfs, in: directory).attach(readOnly: true)
                let capabilities = try await LocalFS().capabilities(at: try DiskFileSystem.path(mountPoint))
                #expect(capabilities.readOnly)
                #expect(!capabilities.trash)
            }
        }

        /// The two forms of one name have different prefixes, because these volumes treat them as equal.
        @Test(arguments: VolumeFormat.allCases, ListingMethod.allCases)
        func namesLeadBackToTheirFile(_ format: VolumeFormat, _ method: ListingMethod) async throws {
            let directory = try await makeDirectory("names-\(method)", on: format)
            let composed = FileName(raw: Data("nfc-\u{e9}.txt".utf8))
            let decomposed = FileName(raw: Data("nfd-e\u{301}.txt".utf8))
            let long = FileName(raw: Data((String(repeating: "a", count: 251) + ".txt").utf8))
            // Decomposed, as HFS+ and exFAT list it, this name has 382 bytes.
            let longest = FileName(raw: Data((String(repeating: "\u{e9}", count: 127) + "b").utf8))
            try #require([composed, decomposed, long, longest].map(\.raw.count) == [10, 11, 255, 255])
            // The size tells which file a name has led to.
            let written: [FileName: UInt64] = [composed: 1, decomposed: 2, long: 3, longest: 4]
            for (name, size) in written {
                try await disk.writeFile(try directory.appending(name), Data(count: Int(size)))
            }

            let fileSystem = LocalFS(listing: method)
            let entries = try await fileSystem.entries(directory)
            try await expectNamesOfReaddir(entries, in: directory)
            let listed = entries.filter { !isAppleDouble($0) }
            #expect(Set(listed.map(\.size)) == [1, 2, 3, 4])
            for entry in listed {
                #expect(try await fileSystem.stat(directory.appending(entry.name), followSymlinks: false) == entry)
            }
            for (name, size) in written {
                #expect(try await fileSystem.stat(directory.appending(name), followSymlinks: false).size == size)
            }

            let names = Set(listed.map(\.name))
            switch format {
            case .apfs, .apfsCaseSensitive: #expect(names == Set(written.keys))
            case .hfsPlus:
                #expect(names.contains(FileName(raw: Data("nfc-e\u{301}.txt".utf8))))
                #expect(names.isSuperset(of: [decomposed, long]))
            case .exFAT: break  // its form is not documented
            }
        }

        /// HFS+ stores the byte as "%E9". APFS and exFAT refuse the name, and then the error is that of the system.
        @Test(arguments: VolumeFormat.allCases)
        func aNameThatIsNotUTF8(_ format: VolumeFormat) async throws {
            let directory = try await makeDirectory("bytes", on: format)
            let path = try directory.appending(FileName(raw: Data("caf".utf8) + [0xE9]))
            let fileSystem = LocalFS()
            let (descriptor, _) = call(path) { open($0, O_WRONLY | O_CREAT | O_EXCL, 0o644) }
            if descriptor >= 0 {
                try #require(write(descriptor, "x", 1) == 1)
                close(descriptor)
                let entries = try await fileSystem.entries(directory)
                try await expectNamesOfReaddir(entries, in: directory)
                let entry = try #require(entries.first { !isAppleDouble($0) })
                for path in [path, try directory.appending(entry.name)] {
                    #expect(try await fileSystem.stat(path, followSymlinks: false).size == 1)
                    #expect(try await fileSystem.readAll(path) == Data("x".utf8))
                }
            } else {
                var info = stat()
                let (found, statCode) = call(path) { lstat($0, &info) }
                let (opened, openCode) = call(path) { open($0, O_RDONLY) }
                try #require(found == -1 && opened == -1)
                await #expect(throws: posixError(statCode, path)) {
                    try await fileSystem.stat(path, followSymlinks: false)
                }
                await #expect(throws: posixError(openCode, path)) { try await fileSystem.openRead(path, offset: 0) }
            }
        }

        @Test(arguments: ListingMethod.allCases)
        func aDirectoryWithoutPermissionsIsDenied(_ method: ListingMethod) async throws {
            let directory = try await makeDirectory("denied-\(method)", on: .apfs)
            let path = DiskFileSystem.filePath(directory)
            try #require(chmod(path, 0) == 0)
            defer { chmod(path, 0o700) }
            await #expect(throws: VFSError.permissionDenied(directory)) {
                try await LocalFS(listing: method).entries(directory)
            }
        }

        @Test(arguments: ListingMethod.allCases)
        func linkLoopsDanglingLinksAndAFIFONeverHang(_ method: ListingMethod) async throws {
            let directory = try await makeDirectory("special-\(method)", on: .apfs)
            for (name, target) in [("loop1", "loop2"), ("loop2", "loop1"), ("dangling", "nowhere")] {
                try await disk.createSymlink(at: try directory.appending(name), target: target)
            }
            let fifo = try directory.appending("fifo")
            try #require(mkfifo(DiskFileSystem.filePath(fifo), 0o600) == 0)

            let fileSystem = LocalFS(listing: method)
            let limit = FIFOTimeLimit(fifo, .seconds(20))
            defer { #expect(!limit.finish(), "A call waited for a writer of the FIFO") }
            let entries = try await fileSystem.entries(directory)
            #expect(
                Dictionary(uniqueKeysWithValues: entries.map { ($0.name.display, $0.kind) })
                    == ["loop1": .symlink, "loop2": .symlink, "dangling": .symlink, "fifo": .other])
            #expect(entries.first { $0.name.display == "loop1" }?.symlinkTarget == "loop2")
            let loop = try directory.appending("loop1")
            await #expect(throws: VFSError.notFound(loop)) { try await fileSystem.entries(loop) }
            await #expect(throws: VFSError.notADirectory(fifo)) { try await fileSystem.entries(fifo) }
            await #expect(throws: VFSError.unsupported(operation: "openRead")) {
                try await fileSystem.openRead(fifo, offset: 0)
            }
        }

        private func volume(_ format: VolumeFormat) throws -> VFSPath {
            try DiskFileSystem.path(try #require(DiskImages.current?.mountPoints[format]))
        }

        private func makeDirectory(_ name: String, on format: VolumeFormat) async throws -> VFSPath {
            let path = try volume(format).appending(name)
            try await disk.createDirectory(path)
            return path
        }

        private func expectNamesOfReaddir(_ entries: [Entry], in directory: VFSPath) async throws {
            let names = try await disk.entries(directory).map(\.name)
            #expect(entries.count == names.count)
            #expect(Set(entries.map(\.name)) == Set(names))
        }
    }

    /// Where exFAT keeps extended attributes.
    private func isAppleDouble(_ entry: Entry) -> Bool {
        entry.name.raw.starts(with: Data("._".utf8))
    }

    private func status(_ path: VFSPath) throws -> stat {
        var info = stat()
        try #require(call(path) { lstat($0, &info) }.result == 0)
        return info
    }

    /// Makes a system call with the raw bytes of the path, and returns `errno` too.
    private func call(_ path: VFSPath, _ body: (UnsafePointer<CChar>) -> Int32) -> (result: Int32, code: Int32) {
        let bytes: [UInt8] = path.components.flatMap { Data("/".utf8) + $0.raw } + [0]
        return bytes.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer {
            let result = body($0.baseAddress!)
            return (result, errno)
        }
    }

    /// Releases a call that waits for a writer of the FIFO, so that a wrong implementation fails and does not hang. It
    /// runs on a queue of its own, because the stuck calls can hold every thread of the shared pool.
    private final class FIFOTimeLimit: Sendable {
        private enum State {
            case running, reached, finished
        }

        private let state = Mutex(State.running)

        init(_ fifo: VFSPath, _ limit: DispatchTimeInterval) {
            DispatchQueue(label: "fifo limit").asyncAfter(deadline: .now() + limit) { [self] in
                state.withLock { if $0 == .running { $0 = .reached } }
                // Again and again, because the next call can get stuck too.
                while state.withLock({ $0 == .reached }) {
                    let (descriptor, _) = call(fifo) { open($0, O_RDWR | O_NONBLOCK) }
                    usleep(100_000)
                    close(descriptor)
                }
            }
        }

        /// Returns whether the limit was reached.
        func finish() -> Bool {
            state.withLock { state in
                defer { state = .finished }
                return state == .reached
            }
        }
    }
#endif
