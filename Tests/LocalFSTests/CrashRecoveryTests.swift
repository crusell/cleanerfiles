#if canImport(Darwin)
    import Darwin
    import EngineProtocol
    import Foundation
    import LocalFS
    import TestSupport
    import Testing
    import TransferEngine
    import VFS

    private let mebibyte: UInt64 = 1 << 20
    private let fileSize = 64 * mebibyte
    private let killedAfter = 20 * mebibyte
    private let seed: UInt64 = 1
    private let sourceID = UUID()

    /// testing.md section 9. The engine that copies is a process of its own, which kills itself in the middle.
    @Suite(.tags(.localDisk, .local), .timeLimit(.minutes(5)))
    struct LocalDisk_Transfer_CrashRecovery {
        @Test func aCopyOfAKilledEngineGoesOnWhereItStopped() async throws {
            try await withKilledCopy { directory, partSize in
                let offsets = try await finish(directory, systemBootedAt: .distantPast)
                #expect(offsets == [partSize])
            }
        }

        /// What the killed engine wrote had perhaps not reached the disk when the Mac went down.
        @Test func afterARestartOfTheMacItStartsFromZero() async throws {
            try await withKilledCopy { directory, _ in
                let offsets = try await finish(directory, systemBootedAt: Date())
                #expect(offsets == [0])
            }
        }

        /// `body` gets the directory that a killed engine has left, and how much of the file is there.
        private func withKilledCopy(_ body: (_ directory: URL, _ partSize: UInt64) async throws -> Void) async throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = Self.destination(in: directory)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

            await #expect(processExitsWith: .signal(SIGKILL)) {
                [path = directory.path as String, sourceID = sourceID as UUID] in
                try await LocalDisk_Transfer_CrashRecovery.copyUntilKilled(URL(fileURLWithPath: path), from: sourceID)
            }

            let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try #require(names.count == 1)
            #expect(names[0].hasSuffix(".cfmpart"))
            let partSize = try Self.size(of: destination.appendingPathComponent(names[0]))
            #expect(partSize >= killedAfter - UInt64(ItemCopy.chunkSize))
            #expect(partSize < fileSize)
            // The journal was not closed: its last changes are only in the log.
            #expect(try Self.size(of: Self.journal(in: directory).appendingPathComponent("journal.sqlite-wal")) > 0)

            try await body(directory, partSize)
        }

        /// In the child. Returns only if something is wrong, and then the child ends with another status.
        private static func copyUntilKilled(_ directory: URL, from id: UUID) async throws {
            let disk = FaultyFileSystem(
                LocalFS(), faults: [.hook(.write, atBytes: killedAfter) { kill(getpid(), SIGKILL) }])
            let source = DatedSource(id: id)
            let (changes, continuation) = AsyncStream.makeStream(of: Job.self)
            let queue = try await open(directory, .distantPast, source, disk) { continuation.yield($0) }
            let place = Location(
                fileSystem: .local, path: try DiskFileSystem.path(Self.destination(in: directory).path))
            let file = Location(fileSystem: source.id, path: try VFSPath(components: [DatedSource.name]))
            try await queue.submit(
                JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: place)))
            try await withDeadline(.seconds(180)) {
                for await job in changes where job.state.isTerminal { return }
            }
        }

        /// A new engine finishes what the killed one has left. Returns the offsets at which it opened the source.
        private func finish(_ directory: URL, systemBootedAt: Date) async throws -> [UInt64] {
            let source = DatedSource(id: sourceID)
            let ends = Recorder<Job>()
            let queue = try await Self.open(directory, systemBootedAt, source, LocalFS()) { job in
                if job.state.isTerminal { ends.append(job) }
            }
            try await withDeadline(.seconds(180)) {
                while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            }

            let jobs = try await queue.jobs()
            #expect(ends.values.map(\.state) == [.completed])
            #expect(jobs.map(\.state) == [.completed])
            #expect(jobs.first?.counters.itemsTotal == 1)
            #expect(jobs.first?.counters.itemsDone == 1)
            #expect(jobs.first?.counters.bytesDone == fileSize)

            let destination = Self.destination(in: directory)
            // Nothing but the file: no temporary name remains.
            let name = DatedSource.name.display
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == [name])
            try Self.expectContent(of: destination.appendingPathComponent(name))
            return source.offsets.values
        }

        private static func open(
            _ directory: URL, _ systemBootedAt: Date, _ source: DatedSource, _ disk: any FileSystem,
            onJobChange: @escaping @Sendable (Job) -> Void
        ) async throws -> TransferQueue {
            try await TransferQueue.open(
                directory: journal(in: directory), engineBuild: "1", systemBootedAt: systemBootedAt,
                sessions: TwoSessions(source: source, disk: disk), settings: EngineSettings(), clock: .system,
                performer: DataPath(), onJobChange: onJobChange)
        }

        private static func journal(in directory: URL) -> URL { directory.appendingPathComponent("journal") }
        private static func destination(in directory: URL) -> URL { directory.appendingPathComponent("destination") }

        private static func size(of file: URL) throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return try #require(attributes[.size] as? UInt64)
        }

        /// Byte for byte, a piece at a time.
        private static func expectContent(of file: URL) throws {
            let content = SeededContent(seed: seed)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var offset: UInt64 = 0
            while true {
                let isEnd = try autoreleasepool {
                    guard let data = try handle.read(upToCount: Int(mebibyte)), !data.isEmpty else { return true }
                    try #require(data == content.bytes(at: offset, count: data.count), "differs after byte \(offset)")
                    offset += UInt64(data.count)
                    return false
                }
                if isEnd { break }
            }
            #expect(offset == fileSize)
        }
    }

    /// One file of `SyntheticFileSystem` with a date, without which no copy is resumed.
    private struct DatedSource: FileSystem {
        static let name = FileName(raw: Data("big".utf8))
        private static let date = Timestamp(
            seconds: 1_000_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

        /// Of each `openRead`.
        let offsets = Recorder<UInt64>()
        private let wrapped: SyntheticFileSystem

        init(id: UUID) {
            wrapped = SyntheticFileSystem(id: .connection(id), files: [Self.name: fileSize], seed: seed)
        }

        var id: FileSystemID { wrapped.id }

        func capabilities(at path: VFSPath) async throws -> Capabilities { try await wrapped.capabilities(at: path) }
        func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { wrapped.list(directory) }
        func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }

        func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
            let entry = try await wrapped.stat(path, followSymlinks: followSymlinks)
            return Entry(
                name: entry.name, kind: entry.kind, size: entry.size, modified: Self.date, isHidden: entry.isHidden,
                backendSpecific: entry.backendSpecific)
        }

        func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
            offsets.append(offset)
            return try await wrapped.openRead(path, offset: offset)
        }

        func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink { throw VFSError.readOnly }
        func createDirectory(_ path: VFSPath) async throws { throw VFSError.readOnly }
        func remove(_ path: VFSPath) async throws { throw VFSError.readOnly }
        func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws { throw VFSError.readOnly }
        func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws { throw VFSError.readOnly }
    }

    private struct TwoSessions: SessionProvider {
        let source: DatedSource
        let disk: any FileSystem

        func status(of fileSystem: FileSystemID) -> SessionStatus {
            SessionStatus(
                isConnected: true, transferSlots: fileSystem == .local ? nil : 4, canResumeRead: true,
                canResumeWrite: true, canRemoveMany: false)
        }

        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
            fileSystem == .local ? disk : source
        }

        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            TransferSession(fileSystem: try await browseSession(fileSystem)) {}
        }
    }
#endif
