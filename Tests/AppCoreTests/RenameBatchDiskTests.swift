#if canImport(Darwin)
    import Darwin
    import EngineClient
    import EngineProtocol
    import Foundation
    import LocalFS
    import TestSupport
    import Testing
    import TransferEngine
    import VFS

    @testable import AppCore

    private struct Disk: SessionProvider {
        func status(of fileSystem: FileSystemID) -> SessionStatus {
            SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem { LocalFS() }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            TransferSession(fileSystem: LocalFS()) {}
        }
    }

    /// A window with the queue of the engine, without the process.
    @MainActor private struct Bench {
        let queue: TransferQueue
        let transfers: TransferQueueModel
        let window: WindowModel

        /// The job when it has ended.
        func run(_ renames: [(String, String)], in folder: Folder) async throws -> Job {
            let pairs = renames.map { RenamePair(from: fileName($0.0), to: fileName($0.1)) }
            let directory = Location(fileSystem: .local, path: folder.path)
            let id = try await transfers.submit(
                JobSpec(operation: .renameBatch(directory: directory, renames: pairs)), from: window.id)
            var ended: Job?
            try await wait {
                ended = try await queue.jobs().first { $0.id == id && $0.state.isTerminal }
                return ended != nil
            }
            return try #require(ended)
        }

        /// Undo or Redo through the window, until it can be taken back again.
        func perform(_ direction: UndoDirection) async throws {
            let undo = window.undo
            try await wait { window.state(of: direction == .undo ? .undo : .redo) == .enabled }
            window.perform(direction == .undo ? .undo : .redo)
            try await wait { !undo.isUnderWay && (direction == .undo ? undo.redo : undo.undo) != nil }
        }

        /// A job with 10,000 items takes minutes on a loaded machine.
        private func wait(_ condition: () async throws -> Bool) async throws {
            let limit = ContinuousClock.now + .seconds(180)
            while try await !condition() {
                try #require(ContinuousClock.now < limit, "The condition was not met in time")
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Compares names by their bytes: as strings, the composed and the decomposed form of a name are equal.
    private func fileName(_ name: String) -> FileName { FileName(raw: Data(name.utf8)) }

    /// A folder of its own on a test image. A file is told from the others by its file number.
    private struct Folder {
        let path: VFSPath

        init(_ format: VolumeFormat) throws {
            let mountPoint = try #require(DiskImages.current?.mountPoints[format])
            path = try DiskFileSystem.path(mountPoint).appending(UUID().uuidString)
            try #require(mkdir(DiskFileSystem.filePath(path), 0o700) == 0)
            try requireOnTestImage(path)
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: DiskFileSystem.filePath(path))
        }

        private func file(_ name: String) -> String { DiskFileSystem.filePath(path) + "/" + name }

        func make(_ names: [String], content: Bool = false) throws {
            for name in names {
                let descriptor = open(file(name), O_WRONLY | O_CREAT | O_EXCL, 0o600)
                try #require(descriptor >= 0, "\(name): \(errno)")
                defer { close(descriptor) }
                if content { try #require(write(descriptor, name, name.utf8.count) == name.utf8.count) }
            }
        }

        func content(_ name: String) -> String? {
            FileManager.default.contents(atPath: file(name)).map { String(decoding: $0, as: UTF8.self) }
        }

        /// The file number under each name, by the bytes of the name as the volume has them. One read of the folder.
        func files() throws -> [Data: UInt64] {
            let stream = try #require(opendir(DiskFileSystem.filePath(path)))
            defer { closedir(stream) }
            var files: [Data: UInt64] = [:]
            while let entry = readdir(stream) {
                let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
                let name = Data(bytes: start, count: strlen(start.assumingMemoryBound(to: CChar.self)))
                if name == Data(".".utf8) || name == Data("..".utf8) { continue }
                files[name] = entry.pointee.d_ino
            }
            return files
        }
    }

    /// What the folder has after these renames, all at once.
    private func renamed(_ files: [Data: UInt64], _ renames: [(String, String)]) throws -> [Data: UInt64] {
        var after = files
        for (from, _) in renames { after[Data(from.utf8)] = nil }
        for (from, to) in renames {
            let number = try #require(files[Data(from.utf8)])
            after[Data(to.utf8)] = number
        }
        return after
    }

    /// Without printing 10,000 names when it does not hold.
    private func expectSame(
        _ found: [Data: UInt64], _ expected: [Data: UInt64], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let wrong = Set(found.keys).union(expected.keys).filter { found[$0] != expected[$0] }
        let examples = wrong.map { String(decoding: $0, as: UTF8.self) }.sorted().prefix(10)
        #expect(
            wrong.isEmpty, "\(wrong.count) names are wrong, for example \(examples)", sourceLocation: sourceLocation)
        let temporary = found.keys.filter { $0.starts(with: Data(".cfm-".utf8)) }.count
        #expect(temporary == 0, "Temporary names are left", sourceLocation: sourceLocation)
    }

    /// 10,000 renames: plain ones, swaps, cycles of several lengths, one open chain and changes of case only.
    private func manyRenames() -> (names: [String], renames: [(String, String)]) {
        var renames: [(String, String)] = []
        for index in 0..<4000 { renames.append(("plain-\(index)", "renamed-\(index)")) }
        for index in 0..<1000 {
            let (first, second) = ("swap-\(index)-a", "swap-\(index)-b")
            renames += [(first, second), (second, first)]
        }
        var (start, turn) = (0, 0)
        while start < 2000 {
            let length = min([3, 4, 5, 7, 11, 100][turn % 6], 2000 - start)
            for index in 0..<length {
                renames.append(("cycle-\(start + index)", "cycle-\(start + (index + 1) % length)"))
            }
            (start, turn) = (start + length, turn + 1)
        }
        // The free end is the last, so the order of the pairs cannot be the order of the renames.
        for index in 0..<1000 { renames.append(("chain-\(index)", "chain-\(index + 1)")) }
        for index in 0..<1000 { renames.append(("case-\(index)", "CASE-\(index)")) }
        return (renames.map(\.0), renames)
    }

    private let bothFormats: [VolumeFormat] = [.apfs, .apfsCaseSensitive]

    /// Nothing goes to the Trash: every job is a rename in a folder on a test image.
    @Suite(
        .serialized, .tags(.localDisk, .local), .timeLimit(.minutes(10)),
        DiskImageTrait([.apfs, .apfsCaseSensitive]))
    @MainActor
    struct LocalDisk_Transfer_RenameBatch {
        private func withBench(_ format: VolumeFormat, _ body: (Bench, Folder) async throws -> Void) async throws {
            let journal = FileManager.default.temporaryDirectory.appending(path: "rename-batch-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: journal) }
            let folder = try Folder(format)
            defer { folder.remove() }
            let (changes, continuation) = AsyncStream.makeStream(of: Job.self)
            let queue = try await TransferQueue.open(
                directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: Disk(),
                settings: EngineSettings(), clock: .system, performer: DataPath(),
                onJobChange: { continuation.yield($0) })
            let transfers = TransferQueueModel(
                engine: JobEngine(
                    send: { request in
                        switch request {
                        case .submit(let spec): .jobID(try await queue.submit(spec))
                        case .listJobs: .jobs(try await queue.jobs())
                        case .jobItems(let id, let page): .jobItems(try await queue.items(of: id, page: page))
                        default: .done
                        }
                    }, status: { JobEngineDouble.running }, renewSession: {}, allowRelaunch: {}))
            let root = Location(fileSystem: .local, path: .root)
            let window = WindowModel(
                first: PaneModel(tab: TabModel(location: root)), second: PaneModel(tab: TabModel(location: root)),
                transfers: transfers)
            let follower = Task { for await _ in changes { await transfers.load() } }
            defer { follower.cancel() }
            try await body(Bench(queue: queue, transfers: transfers, window: window), folder)
        }

        private func expectAllDone(_ job: Job, _ count: Int, sourceLocation: SourceLocation = #_sourceLocation) throws {
            try #require(
                job.state == .completed && job.counters.itemsDone == count && job.counters.itemsFailed == 0,
                "\(job.state): \(job.counters.itemsDone) done, \(job.counters.itemsFailed) failed",
                sourceLocation: sourceLocation)
        }

        @Test(arguments: bothFormats)
        func tenThousandEntriesAreRenamedAndUndoRestoresEveryName(_ format: VolumeFormat) async throws {
            try await withBench(format) { bench, folder in
                let (names, renames) = manyRenames()
                try #require(renames.count == 10_000)
                try folder.make(names)
                let before = try folder.files()
                try #require(before.count == 10_000)
                let after = try renamed(before, renames)

                let job = try await bench.run(renames, in: folder)
                try expectAllDone(job, 10_000)
                expectSame(try folder.files(), after)

                try await bench.perform(.undo)
                expectSame(try folder.files(), before)
                #expect(bench.window.undo.redo == UndoOffer(kind: .rename, count: 10_000))

                guard format == .apfs else { return }
                try await bench.perform(.redo)
                expectSame(try folder.files(), after)
            }
        }

        @Test(arguments: bothFormats)
        func aNameCanChangeItsUnicodeFormOnly(_ format: VolumeFormat) async throws {
            try await withBench(format) { bench, folder in
                // Precomposed and decomposed, in both directions.
                let renames = [("\u{E9}-composed", "e\u{301}-composed"), ("o\u{308}-parts", "\u{F6}-parts")]
                try folder.make(renames.map(\.0))
                let before = try folder.files()
                let job = try await bench.run(renames, in: folder)
                try expectAllDone(job, 2)
                expectSame(try folder.files(), try renamed(before, renames))
            }
        }

        @Test func targetsThatDifferInCaseOnlyAreRefusedWhereTheyAreOneName() async throws {
            try await withBench(.apfs) { bench, folder in
                try folder.make(["a", "b", "c"])
                let before = try folder.files()
                let job = try await bench.run([("a", "Name"), ("b", "name"), ("c", "d")], in: folder)
                #expect(job.state == .failed)
                #expect(job.counters.itemsDone == 0 && job.counters.itemsFailed == 3)
                expectSame(try folder.files(), before)
            }
        }

        @Test func targetsThatDifferInCaseAreTwoNamesWhereCaseCounts() async throws {
            try await withBench(.apfsCaseSensitive) { bench, folder in
                let renames = [("a", "Name"), ("b", "name")]
                try folder.make(renames.map(\.0))
                let before = try folder.files()
                try expectAllDone(try await bench.run(renames, in: folder), 2)
                expectSame(try folder.files(), try renamed(before, renames))
            }
        }

        @Test(arguments: bothFormats)
        func aFileUnderATargetNameStaysAndTheRestGoesOn(_ format: VolumeFormat) async throws {
            try await withBench(format) { bench, folder in
                try folder.make(["a", "b", "d", "taken"], content: true)
                let before = try folder.files()
                let job = try await bench.run([("a", "taken"), ("b", "c"), ("d", "e")], in: folder)
                #expect(job.state == .completedWithErrors)
                #expect(job.counters.itemsDone == 2 && job.counters.itemsFailed == 1)
                let items = try await bench.transfers.allItems(of: job.id)
                let taken = try folder.path.appending("taken")
                #expect(items.filter { $0.state == .failed }.map(\.lastError) == [.alreadyExists(taken)])
                expectSame(try folder.files(), try renamed(before, [("b", "c"), ("d", "e")]))
                #expect(folder.content("taken") == "taken" && folder.content("a") == "a")
            }
        }

        /// To the system, a rename of one hard link to another of the same file does nothing.
        @Test(arguments: bothFormats)
        func twoHardLinksCanSwapTheirNames(_ format: VolumeFormat) async throws {
            try await withBench(format) { bench, folder in
                try folder.make(["a"], content: true)
                let base = DiskFileSystem.filePath(folder.path)
                try #require(link(base + "/a", base + "/b") == 0)
                let before = try folder.files()
                try expectAllDone(try await bench.run([("a", "b"), ("b", "a")], in: folder), 2)
                expectSame(try folder.files(), before)
                #expect(folder.content("a") == "a" && folder.content("b") == "a")
            }
        }
    }
#endif
