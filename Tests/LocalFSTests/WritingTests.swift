#if canImport(Darwin)
    import Darwin
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    extension LocalDisk_Local_Mutations {
        /// `openWrite` on a file of 8 bytes, or on a new one for `create`.
        enum WritingMode: CaseIterable, Sendable {
            case create, truncate, resume

            var mode: WriteOptions.Mode {
                switch self {
                case .create: .create
                case .truncate: .truncate
                case .resume: .resume(at: 8)
                }
            }

            var name: String { self == .create ? "new" : "file" }

            /// What the file holds after "data" was written to it.
            func result(_ original: String) -> String { self == .resume ? original + "data" : "data" }
        }

        // MARK: - What can be opened

        @Test(arguments: [VolumeFormat.apfs, .exFAT], WritingMode.allCases)
        func writingToADirectory(_ format: VolumeFormat, _ mode: WritingMode) async throws {
            let directory = try await Self.directory(format)
            for path in [directory, .root] {
                await #expect(throws: VFSError.isADirectory(path)) {
                    try await LocalFS().openWrite(path, options: WriteOptions(mode: mode.mode))
                }
            }
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func writingToAMissingOrExistingFile(_ format: VolumeFormat) async throws {
            let (file, _) = try await makeFile(format)
            await #expect(throws: VFSError.alreadyExists(file)) {
                try await LocalFS().openWrite(file, options: WriteOptions(mode: .create))
            }
            #expect(try text(file) == "original")

            let missing = try sibling(of: file, "missing")
            await #expect(throws: VFSError.notFound(missing)) {
                try await LocalFS().openWrite(missing, options: WriteOptions(mode: .resume(at: 0)))
            }
            #expect(!itemExists(missing))
            try await LocalFS().writeFile(missing, Data("data".utf8), options: WriteOptions(mode: .truncate))
            #expect(try text(missing) == "data")
        }

        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func writingToANameThatIsNotUTF8(_ format: VolumeFormat) async throws {
            let path = try await Self.directory(format).appending(FileName(raw: Data([0x61, 0xFF])))
            for mode in [WriteOptions.Mode.create, .truncate] {
                await #expect(throws: VFSError.nameInvalid("a\u{FFFD}")) {
                    try await LocalFS().openWrite(path, options: WriteOptions(mode: mode))
                }
            }
        }

        /// Opening one for writing would wait for a reader, or succeed when there is one.
        @Test(.timeLimit(.minutes(5)), arguments: [false, true])
        func writingToAFIFONeverBlocks(_ hasReader: Bool) async throws {
            let fifo = try await Self.directory(.apfs).appending("fifo")
            try #require(mkfifo(DiskFileSystem.filePath(fifo), 0o600) == 0)
            let reader = hasReader ? open(DiskFileSystem.filePath(fifo), O_RDONLY | O_NONBLOCK) : -1
            defer { if reader != -1 { close(reader) } }
            try #require(!hasReader || reader != -1)
            for mode in [WriteOptions.Mode.truncate, .resume(at: 0)] {
                await #expect(throws: VFSError.unsupported(operation: "openWrite")) {
                    try await LocalFS().openWrite(fifo, options: WriteOptions(mode: mode))
                }
            }
            await #expect(throws: VFSError.alreadyExists(fifo)) {
                try await LocalFS().openWrite(fifo, options: WriteOptions(mode: .create))
            }
            #expect(try itemStatus(fifo).st_mode & S_IFMT == S_IFIFO)
        }

        /// In the temporary directory, because the path on an image is too long for a socket.
        @Test func writingToASocket() async throws {
            let path = try temporaryDirectory.appending("s-\(UUID().uuidString.prefix(8))")
            let socket = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(socket) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(DiskFileSystem.filePath(path).utf8)
            try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            try #require(result == 0)
            defer { unlink(DiskFileSystem.filePath(path)) }
            for mode in [WriteOptions.Mode.truncate, .resume(at: 0)] {
                await #expect(throws: VFSError.unsupported(operation: "openWrite")) {
                    try await LocalFS().openWrite(path, options: WriteOptions(mode: mode))
                }
            }
        }

        /// `O_NONBLOCK` is for the opening only.
        @Test(arguments: WritingMode.allCases)
        func writingWaitsForTheVolume(_ mode: WritingMode) async throws {
            let (file, _) = try await makeFile(.apfs)
            let path = try sibling(of: file, mode.name)
            let sink = try await LocalFS().openWrite(path, options: WriteOptions(mode: mode.mode))
            let flags = try descriptors(of: path).map { fcntl($0, F_GETFL) }
            #expect(flags.count == 1)
            #expect(flags.allSatisfy { $0 & O_NONBLOCK == 0 })
            await sink.abort()
            #expect(try descriptors(of: path).isEmpty)
        }

        @Test func writingToAFileInADirectoryThatCannotBeChanged() async throws {
            let (file, _) = try await makeFile(.apfs)
            let directory = DiskFileSystem.filePath(try #require(file.parent))
            try #require(chmod(directory, 0o555) == 0)
            defer { chmod(directory, 0o755) }
            try await LocalFS().writeFile(file, Data("data".utf8), options: WriteOptions(mode: .truncate))
            #expect(try text(file) == "data")
            let new = try sibling(of: file, "new")
            for mode in [WriteOptions.Mode.create, .truncate] {
                await #expect(throws: VFSError.permissionDenied(new)) {
                    try await LocalFS().openWrite(new, options: WriteOptions(mode: mode))
                }
            }
        }

        // MARK: - Resuming

        @Test(arguments: [VolumeFormat.apfs, .exFAT], [0, 7, 9, UInt64(Int64.max), UInt64(Int64.max) + 1, .max])
        func writingResumedAtAWrongOffset(_ format: VolumeFormat, _ offset: UInt64) async throws {
            let (file, _) = try await makeFile(format)
            if format == .apfs { try #require(chmod(DiskFileSystem.filePath(file), 0o4755) == 0) }
            let before = try itemStatus(file)
            let error = VFSError.unsupported(operation: "resume at an offset that is not the current length")
            await #expect(throws: error) {
                try await LocalFS().openWrite(file, options: WriteOptions(mode: .resume(at: offset)))
            }
            let after = try itemStatus(file)
            #expect(try text(file) == "original")
            #expect(after.st_mode == before.st_mode)
            #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
            #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        }

        /// Pause ends a sink with `abort`, and resuming continues the partial file.
        @Test(arguments: [VolumeFormat.apfs, .exFAT])
        func writingAbortedAndResumed(_ format: VolumeFormat) async throws {
            let path = try await Self.directory(format).appending("file")
            let content = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
            let sink = try await LocalFS().openWrite(path, options: WriteOptions(mode: .create))
            try await sink.write(content.prefix(100_001))
            await sink.abort()
            await sink.abort()
            #expect(try fileContent(of: path) == content.prefix(100_001))
            await #expect(throws: VFSError.unsupported(operation: "write")) { try await sink.write(content) }
            await #expect(throws: VFSError.unsupported(operation: "finish")) { try await sink.finish() }
            #expect(try fileContent(of: path) == content.prefix(100_001))

            let second = try await LocalFS().openWrite(path, options: WriteOptions(mode: .resume(at: 100_001)))
            // A slice, whose indices do not start at 0.
            try await second.write(content[100_001..<200_000])
            try await second.write(content[200_000...])
            try await second.finish()
            await second.abort()
            await #expect(throws: VFSError.unsupported(operation: "write")) { try await second.write(content) }
            await #expect(throws: VFSError.unsupported(operation: "finish")) { try await second.finish() }
            #expect(try fileContent(of: path) == content)
        }

        // MARK: - Mode bits, dates and flags

        enum WritingContent: CaseIterable, Sendable {
            case truncated, truncatedAndEmpty, resumed, resumedAndEmpty

            var mode: WriteOptions.Mode {
                self == .truncated || self == .truncatedAndEmpty ? .truncate : .resume(at: 8)
            }
            var data: Data { self == .truncated || self == .resumed ? Data("data".utf8) : Data() }
        }

        /// `ftruncate` alone would leave the bits.
        @Test(arguments: WritingContent.allCases, [mode_t(0o4755), 0o2755, 0o6755, 0o1754, 0o754, 0o600])
        func writingClearsTheSetIDBitsOnly(_ content: WritingContent, _ mode: mode_t) async throws {
            let (file, _) = try await makeFile(.apfs)
            try #require(chmod(DiskFileSystem.filePath(file), mode) == 0)
            try #require(try itemStatus(file).st_mode & 0o7777 == mode)

            let sink = try await LocalFS().openWrite(file, options: WriteOptions(mode: content.mode))
            #expect(try itemStatus(file).st_mode & 0o7777 == mode & 0o1777)
            if !content.data.isEmpty { try await sink.write(content.data) }
            try await sink.finish()
            #expect(try itemStatus(file).st_mode & 0o7777 == mode & 0o1777)
            let kept = content.mode == .truncate ? "" : "original"
            #expect(try text(file) == kept + String(decoding: content.data, as: UTF8.self))
        }

        @Test func writingANewFileUsesTheUmask() async throws {
            let mask = umask(0)
            umask(mask)
            let directory = try await Self.directory(.apfs)
            for (name, mode) in [("a", WriteOptions.Mode.create), ("b", .truncate)] {
                let path = try directory.appending(name)
                try await LocalFS().writeFile(path, Data("x".utf8), options: WriteOptions(mode: mode))
                #expect(try itemStatus(path).st_mode & 0o7777 == 0o666 & ~mask)
            }
        }

        /// Nobody else can read the data before the file has its own permissions.
        @Test(arguments: [WriteOptions.Mode.create, .truncate])
        func writingWithPermissions(_ mode: WriteOptions.Mode) async throws {
            let path = try await Self.directory(.apfs).appending("new")
            let options = WriteOptions(mode: mode, permissions: 0o6754)
            let sink = try await LocalFS().openWrite(path, options: options)
            #expect(try itemStatus(path).st_mode & 0o7777 == 0o600)
            try await sink.write(Data("data".utf8))
            #expect(try itemStatus(path).st_mode & 0o7777 == 0o600)
            try await sink.finish()
            #expect(try itemStatus(path).st_mode & 0o7777 == 0o754)
        }

        /// -1 and -2 mean "now" and "leave it" to the system.
        @Test(arguments: [
            (Int32(123_456_789), 123_456_789), (-1, 0), (-2, 0), (.min, 0), (1_000_000_000, 999_999_999),
            (.max, 999_999_999),
        ])
        func writingSetsTheModificationDateOnly(_ nanoseconds: Int32, _ stored: Int) async throws {
            let (file, _) = try await makeFile(.apfs)
            let started = time(nil)
            let accessed = timespec(tv_sec: 1_000_000_000, tv_nsec: 5)
            try #require(utimensat(AT_FDCWD, DiskFileSystem.filePath(file), [accessed, accessed], 0) == 0)
            let modified = Timestamp(
                seconds: 981_173_106, nanoseconds: nanoseconds, precision: .nanosecond, zoneKnown: true)
            try await LocalFS().writeFile(
                file, Data("data".utf8), options: WriteOptions(mode: .truncate, modified: modified))
            let after = try itemStatus(file)
            #expect(after.st_mtimespec.tv_sec == 981_173_106)
            #expect(after.st_mtimespec.tv_nsec == stored)
            // Another program, such as a virus scanner, may have read the file in the meantime.
            let isUnchanged =
                after.st_atimespec.tv_sec == accessed.tv_sec && after.st_atimespec.tv_nsec == accessed.tv_nsec
            #expect(isUnchanged || after.st_atimespec.tv_sec >= started)
        }

        @Test func writingToALockedFileDoesNotUnlockIt() async throws {
            let (file, _) = try await makeFile(.apfs)
            try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_IMMUTABLE)) == 0)
            for mode in [WriteOptions.Mode.truncate, .resume(at: 8)] {
                await #expect(throws: VFSError.permissionDenied(file)) {
                    try await LocalFS().openWrite(file, options: WriteOptions(mode: mode))
                }
            }
            #expect(try itemStatus(file).st_flags & UInt32(UF_IMMUTABLE) != 0)
            #expect(try text(file) == "original")
        }

        /// The content is complete then, but the caller has to know that the mode bits or the date are not.
        @Test(arguments: [
            WriteOptions(mode: .truncate, permissions: 0o600),
            WriteOptions(
                mode: .truncate,
                modified: Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)),
        ])
        func writingToAFileThatIsLockedMeanwhile(_ options: WriteOptions) async throws {
            let (file, _) = try await makeFile(.apfs)
            let sink = try await LocalFS().openWrite(file, options: options)
            try await sink.write(Data("data".utf8))
            let before = try itemStatus(file)
            try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_IMMUTABLE)) == 0)
            await #expect(throws: VFSError.attributesNotSet) { try await sink.finish() }
            #expect(try descriptors(of: file).isEmpty)
            let after = try itemStatus(file)
            #expect(after.st_flags & UInt32(UF_IMMUTABLE) != 0)
            #expect(after.st_mode == before.st_mode)
            #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
            #expect(try text(file) == "data")
        }

        // MARK: - The no-follow rule

        /// Every mode would succeed in `place` and in `victim`.
        private func prepareSwap() async throws -> DirectorySwap {
            let swap = try await DirectorySwap(in: try await Self.directory(.apfs))
            for (parent, text) in [(swap.place, "original"), (swap.victim, "victim..")] {
                try await DiskFileSystem().writeFile(parent.appending("file"), Data(text.utf8))
                try await DiskFileSystem().createDirectory(parent.appending("folder"))
                try await DiskFileSystem().writeFile(
                    parent.appending("folder").appending("file"), Data(text.utf8))
            }
            return swap
        }

        @Test(arguments: WritingMode.allCases, ListingMethod.allCases)
        func writingThroughASymlinkInThePathIsRefused(_ mode: WritingMode, _ method: ListingMethod) async throws {
            let swap = try await prepareSwap()
            let link = try swap.place.appending("link")
            try await DiskFileSystem().createSymlink(at: link, target: DiskFileSystem.filePath(swap.victim))
            let victim = try swap.victimContents()
            for parent in [link, try link.appending("folder")] {
                await #expect(throws: VFSError.notADirectory(parent)) {
                    try await LocalFS(listing: method).writeFile(
                        parent.appending(mode.name), Data("data".utf8), options: WriteOptions(mode: mode.mode))
                }
            }
            #expect(try swap.victimContents() == victim)
        }

        @Test(arguments: WritingMode.allCases, ListingMethod.allCases)
        func writingWithASwapAfterTheParentWasOpened(_ mode: WritingMode, _ method: ListingMethod) async throws {
            let swap = try await prepareSwap()
            let victim = try swap.victimContents()
            let path = try swap.place.appending(mode.name)
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: path))
            try await fileSystem.writeFile(path, Data("data".utf8), options: WriteOptions(mode: mode.mode))
            #expect(swap.wasMade)
            var expected = ["file": "original", "folder": "directory", "folder/file": "original"]
            expected[mode.name] = mode.result("original")
            #expect(try swap.movedContents() == expected)
            #expect(try swap.victimContents() == victim)
        }

        @Test(arguments: WritingMode.allCases, ListingMethod.allCases)
        func writingWithASwapBeforeTheParentIsOpened(_ mode: WritingMode, _ method: ListingMethod) async throws {
            let swap = try await prepareSwap()
            let victim = try swap.victimContents()
            let fileSystem = LocalFS(listing: method, willBlock: swap.hook(at: swap.place))
            await #expect(throws: VFSError.notADirectory(swap.place)) {
                try await fileSystem.writeFile(
                    swap.place.appending(mode.name), Data("data".utf8), options: WriteOptions(mode: mode.mode))
            }
            #expect(swap.wasMade)
            #expect(
                try swap.movedContents() == ["file": "original", "folder": "directory", "folder/file": "original"])
            #expect(try swap.victimContents() == victim)
        }

        @Test(arguments: WritingMode.allCases)
        func writingToASymlinkItself(_ mode: WritingMode) async throws {
            let (file, _) = try await makeFile(.apfs)
            for target in ["file", "missing"] {
                let link = try sibling(of: file, "link to \(target)")
                try await DiskFileSystem().createSymlink(at: link, target: target)
                let error = mode == .create ? VFSError.alreadyExists(link) : .unsupported(operation: "openWrite")
                await #expect(throws: error) {
                    try await LocalFS().openWrite(link, options: WriteOptions(mode: mode.mode))
                }
                #expect(try itemStatus(link).st_mode & S_IFMT == S_IFLNK)
            }
            #expect(try text(file) == "original")
            #expect(!itemExists(try sibling(of: file, "missing")))
        }

        // MARK: - The sink

        /// Writes three bytes and then fails, as on a volume that fills up.
        @Test(arguments: [(-1, ENOSPC, VFSError.insufficientSpace), (-1, EACCES, nil), (0, 0, nil)])
        func writingThatFailsPartWay(_ result: Int, _ code: Int32, _ expected: VFSError?) async throws {
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let error =
                expected ?? (result == 0 ? posixError(EIO, file) : .permissionDenied(file))
            let calls = Atomic(0)
            let sink = FileSink(
                descriptor: descriptor, options: WriteOptions(mode: .truncate, permissions: 0o640), path: file,
                queue: BlockingQueue(),
                write: { descriptor, bytes, count in
                    if calls.add(1, ordering: .relaxed).newValue == 1 { return write(descriptor, bytes, min(count, 3)) }
                    errno = code
                    return result
                })
            await #expect(throws: error) { try await sink.write(Data("data".utf8)) }
            #expect(calls.load(ordering: .relaxed) == 2)
            await #expect(throws: error) { try await sink.write(Data("more".utf8)) }
            await #expect(throws: error) { try await sink.finish() }
            await #expect(throws: error) { try await sink.finish() }
            #expect(calls.load(ordering: .relaxed) == 2)
            #expect(try itemStatus(file).st_mode & 0o7777 != 0o640)
            await sink.abort()
            #expect(try descriptors(of: file).isEmpty)
            #expect(try text(file) == "datginal")
        }

        @Test func writingGoesOnAfterAnInterruption() async throws {
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let calls = Atomic(0)
            let sink = FileSink(
                descriptor: descriptor, options: WriteOptions(mode: .truncate), path: file, queue: BlockingQueue(),
                write: { descriptor, bytes, count in
                    if calls.add(1, ordering: .relaxed).newValue.isMultiple(of: 2) {
                        return write(descriptor, bytes, min(count, 3))
                    }
                    errno = EINTR
                    return -1
                })
            try await sink.write(Data("0123456789".utf8))
            try await sink.write(Data())
            try await sink.finish()
            #expect(try text(file) == "0123456789")
        }

        @Test func writingByACancelledTask() async throws {
            let (file, _) = try await makeFile(.apfs)
            let sink = try await LocalFS().openWrite(file, options: WriteOptions(mode: .resume(at: 8)))
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await sink.write(Data("data".utf8))
            }
            await #expect(throws: VFSError.cancelled) { try await task.value }
            // The data is missing, so the file must not pass for complete.
            await #expect(throws: VFSError.cancelled) { try await sink.finish() }
            await sink.abort()
            #expect(try text(file) == "original")
        }

        /// A network volume may report only then that data was lost. No descriptor has this number, so that the test
        /// cannot close one of another test.
        @Test func writingThatFailsWhenTheFileIsClosed() async throws {
            let file = try await Self.directory(.apfs).appending("file")
            let sink = FileSink(
                descriptor: .max, options: WriteOptions(mode: .create), path: file, queue: BlockingQueue())
            await #expect(throws: posixError(EBADF, file)) { try await sink.finish() }
        }

        @Test func writingHappensOneCallAtATime() async throws {
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let sink = FileSink(
                descriptor: descriptor, options: WriteOptions(mode: .truncate), path: file, queue: BlockingQueue(),
                write: { write($0, $1, min($2, 100)) })
            try await withThrowingTaskGroup(of: Void.self) { group in
                for byte in UInt8(0)..<8 {
                    group.addTask { try await sink.write(Data(repeating: byte, count: 1000)) }
                }
                try await group.waitForAll()
            }
            try await sink.finish()
            let bytes = [UInt8](try fileContent(of: file))
            #expect(bytes.count == 8000)
            let runs = stride(from: 0, to: bytes.count, by: 1000).map { Set(bytes[$0..<min($0 + 1000, bytes.count)]) }
            #expect(runs.allSatisfy { $0.count == 1 })
            #expect(Set(runs).count == 8)
        }

        @Test func writingLeavesNoDescriptor() async throws {
            let (file, _) = try await makeFile(.apfs)
            var sink: (any ByteSink)? = try await LocalFS().openWrite(file, options: WriteOptions(mode: .truncate))
            #expect(try descriptors(of: file).count == 1)
            try await sink?.finish()
            #expect(try descriptors(of: file).isEmpty)

            sink = try await LocalFS().openWrite(file, options: WriteOptions(mode: .truncate))
            #expect(try descriptors(of: file).count == 1)
            sink = nil
            // A worker thread closes it, which can take long on a busy machine.
            let limit = ContinuousClock.now + .seconds(120)
            while try !descriptors(of: file).isEmpty, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try descriptors(of: file).isEmpty)

            // One that was refused after it was opened.
            await #expect(throws: VFSError.self) {
                try await LocalFS().openWrite(file, options: WriteOptions(mode: .resume(at: 1)))
            }
            #expect(try descriptors(of: file).isEmpty)
        }

        // MARK: - The sync of an aborted sink

        /// The sync calls of a sink: `full` stands for `F_FULLFSYNC`, `plain` for `fsync`. Each takes its next error
        /// number from the list, 0 and the end of the list meaning success.
        final class Syncs: Sendable {
            private struct State {
                var full: [Int32]
                var plain: [Int32]
                var calls: [String] = []
            }

            private let state: Mutex<State>

            init(full: [Int32] = [], plain: [Int32] = []) {
                state = Mutex(State(full: full, plain: plain))
            }

            var calls: [String] { state.withLock { $0.calls } }

            fileprivate func sink(
                _ descriptor: Int32, _ file: VFSPath, write: FileSink.WriteCall? = nil
            ) throws -> FileSink {
                var status = stat()
                try #require(fstat(descriptor, &status) == 0)
                let inode = status.st_ino
                let call: @Sendable (Int32, Bool) -> Int32 = { [self] descriptor, isFull in
                    // Not yet closed, so still this file.
                    var status = stat()
                    let isOpen = fstat(descriptor, &status) == 0 && status.st_ino == inode
                    let code = state.withLock { state in
                        state.calls.append((isFull ? "full" : "plain") + (isOpen ? "" : " after close"))
                        let codes = isFull ? \State.full : \State.plain
                        return state[keyPath: codes].isEmpty ? 0 : state[keyPath: codes].removeFirst()
                    }
                    errno = code
                    return code == 0 ? 0 : -1
                }
                return FileSink(
                    descriptor: descriptor, options: WriteOptions(mode: .truncate), path: file, queue: BlockingQueue(),
                    write: write ?? { Darwin.write($0, $1, $2) },
                    fullSync: { call($0, true) }, sync: { call($0, false) })
            }
        }

        /// The sink, after "data" was written to it over "original".
        private func writtenSink(_ syncs: Syncs) async throws -> (VFSPath, FileSink) {
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let sink = try syncs.sink(descriptor, file)
            try await sink.write(Data("data".utf8))
            return (file, sink)
        }

        private func expectEnded(_ sink: FileSink, _ file: VFSPath, leavesGap: Bool, _ content: String) async throws {
            #expect(await sink.leavesGap == leavesGap)
            #expect(try descriptors(of: file).isEmpty)
            #expect(try text(file) == content)
        }

        @Test func writingAbortedIsSyncedBeforeItIsClosed() async throws {
            let syncs = Syncs()
            let (file, sink) = try await writtenSink(syncs)
            #expect(syncs.calls.isEmpty)
            await sink.abort()
            #expect(syncs.calls == ["full"])
            try await expectEnded(sink, file, leavesGap: false, "datainal")
            await sink.abort()
            #expect(syncs.calls == ["full"])
        }

        /// SMB, exFAT and FUSE volumes answer differently.
        @Test(arguments: [ENOTSUP, ENOTTY, EINVAL, EIO, EPROTO])
        func writingAbortedFallsBackToFsync(_ code: Int32) async throws {
            let syncs = Syncs(full: [code])
            let (file, sink) = try await writtenSink(syncs)
            await sink.abort()
            #expect(syncs.calls == ["full", "plain"])
            try await expectEnded(sink, file, leavesGap: false, "datainal")
        }

        @Test func writingAbortedWithoutASyncLeavesAGap() async throws {
            let syncs = Syncs(full: [ENOTSUP], plain: [EIO])
            let (file, sink) = try await writtenSink(syncs)
            #expect(await !sink.leavesGap)
            await sink.abort()
            #expect(syncs.calls == ["full", "plain"])
            try await expectEnded(sink, file, leavesGap: true, "datainal")
            await sink.abort()
            #expect(syncs.calls == ["full", "plain"])
            #expect(await sink.leavesGap)
        }

        @Test func writingAbortedSyncsAgainAfterAnInterruption() async throws {
            let syncs = Syncs(full: [EINTR, EINTR, ENOTSUP], plain: [EINTR])
            let (file, sink) = try await writtenSink(syncs)
            await sink.abort()
            #expect(syncs.calls == ["full", "full", "full", "plain", "plain"])
            try await expectEnded(sink, file, leavesGap: false, "datainal")
        }

        @Test func writingAbortedWithoutAWriteIsNotSynced() async throws {
            let syncs = Syncs()
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let sink = try syncs.sink(descriptor, file)
            try await sink.write(Data())
            await sink.abort()
            #expect(syncs.calls.isEmpty)
            try await expectEnded(sink, file, leavesGap: false, "original")
        }

        /// A write that fails can have written a part of its chunk.
        @Test func writingAbortedAfterAFailedWriteIsSynced() async throws {
            let syncs = Syncs()
            let (file, descriptor) = try await makeFile(.apfs, open: true)
            let sink = try syncs.sink(descriptor, file) { _, _, _ in
                errno = ENOSPC
                return -1
            }
            await #expect(throws: VFSError.insufficientSpace) { try await sink.write(Data("data".utf8)) }
            await sink.abort()
            #expect(syncs.calls == ["full"])
            try await expectEnded(sink, file, leavesGap: false, "original")
        }

        /// A pause and a cancel reach `abort` in a cancelled task.
        @Test func writingAbortedByACancelledTaskIsSynced() async throws {
            let syncs = Syncs()
            let (file, sink) = try await writtenSink(syncs)
            await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                await sink.abort()
            }.value
            #expect(syncs.calls == ["full"])
            try await expectEnded(sink, file, leavesGap: false, "datainal")
        }

        // MARK: - Helpers

        /// A file `file` with the text "original" in a directory of its own, on request opened for writing at its
        /// start.
        private func makeFile(_ format: VolumeFormat, open: Bool = false) async throws -> (VFSPath, Int32) {
            let path = try await Self.directory(format).appending("file")
            try await DiskFileSystem().writeFile(path, Data("original".utf8))
            guard open else { return (path, -1) }
            let descriptor = Darwin.open(DiskFileSystem.filePath(path), O_WRONLY | O_CLOEXEC)
            try #require(descriptor != -1)
            return (path, descriptor)
        }

        private func sibling(of path: VFSPath, _ name: String) throws -> VFSPath {
            try #require(path.parent).appending(name)
        }

        private func text(_ path: VFSPath) throws -> String {
            String(decoding: try fileContent(of: path), as: UTF8.self)
        }

        /// The descriptors of this process that refer to the file.
        private func descriptors(of path: VFSPath) throws -> [Int32] {
            let file = try itemStatus(path)
            return (0..<getdtablesize()).filter { descriptor in
                var info = stat()
                return fstat(descriptor, &info) == 0 && info.st_dev == file.st_dev && info.st_ino == file.st_ino
            }
        }
    }
#endif
