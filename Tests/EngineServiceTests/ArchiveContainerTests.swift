import ArchiveBackend
import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import LocalFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// Archives on this Mac and on a server, as requests and the transfer queue get them (protocols.md sections 9.2 and 9.4).
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(5)))
struct Unit_Engine_Archives: JobFixtures {
    private static let small = [("one", "1"), ("two", "22"), ("three", "333"), ("four", "4444")]

    let fixture = EngineFixture.current!
    private let server = Server()

    // MARK: Helpers

    /// A new engine with the connection to the server.
    private func start(
        clock: EngineClock = .system, _ change: (inout EngineSettings) -> Void = { _ in }
    ) async throws -> (engine: Engine, client: Client) {
        let engine = fixture.makeEngine(clock: clock)
        engine.backends.register(.sftp) { [server] _, _ in Link(server: server) }
        var settings = EngineSettings()
        change(&settings)
        let client = Client(engine)
        client.post(.hello(fixture.hello(settings)))
        try #require(await client.ask(.connect(server.spec, certificatePin: nil)) == .done)
        return (engine, client)
    }

    /// `files/<name>` with that content, as an archive.
    private func localArchive(_ name: String, _ content: Data) throws -> FileSystemID {
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let file = files.appending(path: name)
        try content.write(to: file)
        return .archive(container: try location(file))
    }

    private func remoteArchive(_ name: String, _ content: Data) async throws -> FileSystemID {
        try await server.files.writeFile(.named(name), content, options: WriteOptions(mode: .truncate))
        return server.archive(name)
    }

    private func makeFolder(_ name: String) throws -> Location {
        let folder = files.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try location(folder)
    }

    private func copy(_ names: [String], from archive: FileSystemID, to folder: Location) -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: names.map { SourceRef(location: Location(fileSystem: archive, path: .named($0))) },
                destinationDirectory: folder))
    }

    private func list(_ location: Location, _ client: Client) async throws -> [String] {
        let request = client.post(.list(location, cursor: nil))
        let reply = await request.reply
        guard case .list = reply else { throw Client.Unexpected(reply: reply) }
        return client.events.flatMap { event -> [String] in
            guard case .listingBatch(let batch) = event, batch.requestID == request.id else { return [] }
            return batch.entries.map(\.name.display)
        }
    }

    private func list(_ archive: FileSystemID, _ client: Client) async throws -> [String] {
        try await list(Location(fileSystem: archive, path: .root), client)
    }

    private func items(of job: JobID, _ client: Client) async throws -> [JobItem] {
        let reply = await client.ask(.jobItems(job, page: 0))
        guard case .jobItems(let page) = reply else { throw Client.Unexpected(reply: reply) }
        return page.items
    }

    /// Of a job that must fail completely.
    private func errors(of spec: JobSpec, _ client: Client) async throws -> [VFSError?] {
        let id = try await client.submit(spec)
        try await client.wait(for: id, .failed)
        return try await items(of: id, client).map(\.lastError)
    }

    private func cachedFile(_ reply: Reply?) throws -> CachedFile {
        guard case .cachedFile(let file) = reply else { throw Client.Unexpected(reply: reply) }
        return file
    }

    private var cachedFiles: [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: "\(fixture.support)/cache/Remote")) ?? []
    }

    private func isOpen(_ archive: FileSystemID, _ engine: Engine) -> Bool {
        EngineSessions(pools: engine.pools, archives: engine.archives).status(of: archive).isConnected
    }

    /// Copies four files out of an archive of the server to a folder there, in an engine that ends when all of them are
    /// known and none has arrived. Returns the job.
    private func interruptedCopy(from archive: FileSystemID) async throws -> JobID {
        try await server.files.createDirectory(.named("out"))
        let (_, client) = try await start()
        server.writes.shut()
        let job = try await client.submit(copy(Self.small.map(\.0), from: archive, to: server.location("out")))
        try await waitUntil { [server] in
            let counters = try await client.job(job).counters
            return counters.expansionComplete && counters.itemsTotal == 4 && server.writes.waiterCount > 0
        }
        try #require(await client.ask(.prepareShutdown) == .done)
        server.writes.open()
        return job
    }

    private func expectCopies(in folder: VFSPath) async throws {
        let contents = try await server.files.contents(below: folder)
        #expect(contents == Dictionary(uniqueKeysWithValues: Self.small.map { ($0.0, Data($0.1.utf8)) }))
    }

    // MARK: An archive on this Mac

    @Test func aLocalArchiveIsReadAndCopiedOut() async throws {
        let (engine, client) = try await start()
        let archive = try localArchive("seed.7z", Fixtures.data("archives/seed.7z"))
        let folder = Location(fileSystem: archive, path: .named("names"))

        #expect(try await list(archive, client).contains("names"))
        #expect(try await list(folder, client).count == SeedTree.specialNames.count)
        guard case .entry(let entry) = await client.ask(.stat(folder, followSymlinks: false)) else {
            Issue.record("No entry")
            return
        }
        #expect(entry.kind == .directory)
        #expect(await client.ask(.capabilities(folder)) == .capabilities(ArchiveFS.capabilities))

        let destination = try makeFolder("to")
        let job = try await client.submit(copy(["names"], from: archive, to: destination))
        try await client.wait(for: job, .completed)

        let expected = InMemoryFileSystem()
        let nodes = SeedTree.nodes(symlinks: false).filter { $0.name.display == "names" }
        try await TreeBuilder.build(nodes, in: .root, on: expected)
        let local = try engine.backends.fileSystem(.local)
        #expect(try await local.contents(below: destination.path) == expected.contents(below: .root))
    }

    @Test func nothingIsWrittenIntoAnArchive() async throws {
        let (_, client) = try await start()
        let archive = try localArchive("a.tar", tar(Self.small))
        let root = Location(fileSystem: archive, path: .root)
        let one = Location(fileSystem: archive, path: .named("one"))
        let source = try location(makeTree("source", count: 1).appending(path: "file 0"))

        let operations: [JobSpec.Operation] = [
            .copy(sources: [SourceRef(location: source)], destinationDirectory: root),
            .makeDirectory(at: Location(fileSystem: archive, path: .named("new"))),
            .delete(targets: [one]),
            .renameBatch(
                directory: root,
                renames: [RenamePair(from: FileName(raw: Data("one".utf8)), to: FileName(raw: Data("1".utf8)))]),
        ]
        for operation in operations {
            #expect(try await errors(of: JobSpec(operation: operation), client) == [.readOnly], "\(operation)")
        }
        #expect(await client.ask(.makeName(archive, "new")) == .failure(.readOnly))
    }

    // MARK: An archive on a server

    @Test func aRemoteArchiveIsDownloadedOnce() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))

        #expect(try await list(archive, client) == Self.small.map(\.0))
        #expect(try await list(archive, client) == Self.small.map(\.0))
        let one = Location(fileSystem: archive, path: .named("one"))
        guard case .entry(let entry) = await client.ask(.stat(one, followSymlinks: false)) else {
            Issue.record("No entry")
            return
        }
        #expect(entry.size == 1)
        let destination = try makeFolder("to")
        let job = try await client.submit(copy(["one", "three"], from: archive, to: destination))
        try await client.wait(for: job, .completed)

        #expect(
            try content(of: files.appending(path: "to")) == ["one": Data("1".utf8), "three": Data("333".utf8)])
        #expect(server.downloads(of: "a.tar") == 1)
    }

    @Test func aChangedContainerIsDownloadedAgainByTheNextListing() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        _ = try await list(archive, client)

        _ = try await remoteArchive("a.tar", tar([("new", "content")]))
        // Only a listing looks at the server.
        let one = Location(fileSystem: archive, path: .named("one"))
        guard case .entry = await client.ask(.stat(one, followSymlinks: false)) else {
            Issue.record("No entry")
            return
        }
        #expect(server.downloads(of: "a.tar") == 1)
        #expect(try await list(archive, client) == ["new"])
        #expect(server.downloads(of: "a.tar") == 2)
    }

    /// The walk of `Integration_Archive_RemoteContainer`.
    @Test func aContainerIsKeptAsACacheFileOfItsConnection() async throws {
        let (_, client) = try await start()
        try await expectArchiveOnServer(at: server.location("seed.7z"), through: client) { [server] content in
            try await server.files.writeFile(.named("seed.7z"), content, options: WriteOptions(mode: .truncate))
        }
        #expect(server.downloads(of: "seed.7z") == 2)
    }

    /// The cache itself would download it each time.
    @Test func withoutADateTheSizeDecidesForAnOpenArchive() async throws {
        server.hasDates.withLock { $0 = false }
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        for _ in 0..<3 { _ = try await list(archive, client) }
        #expect(server.downloads(of: "a.tar") == 1)

        _ = try await remoteArchive("a.tar", tar(Self.small + [("five", "55555")]))
        #expect(try await list(archive, client).count == 5)
        #expect(server.downloads(of: "a.tar") == 2)
    }

    /// The system may empty a caches directory.
    @Test func aCopyThatHasGoneIsDownloadedAgain() async throws {
        let (engine, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        _ = try await list(archive, client)
        try FileManager.default.removeItem(atPath: "\(fixture.support)/cache/Remote")

        let job = try await client.submit(copy(["one"], from: archive, to: try makeFolder("to")))
        try await client.wait(for: job, .completed)
        #expect(server.downloads(of: "a.tar") == 2)

        #expect(isOpen(archive, engine))
        let container = server.location("a.tar")
        #expect(
            await client.ask(.removeFromCache(container, purpose: .archive, discardingChanges: false)) == .done)
        #expect(!isOpen(archive, engine))
        #expect(cachedFiles.isEmpty)
    }

    /// Also after a relaunch, when nobody has opened the archive, and with a single session for the download and the job.
    @Test(arguments: [true, false])
    func aJobWaitsForTheDownloadWithoutASlot(keepsCopy: Bool) async throws {
        server.setTransferSessions(1)
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        let job = try await interruptedCopy(from: archive)
        #expect(server.downloads(of: "a.tar") == 1)
        if !keepsCopy {
            try FileManager.default.removeItem(atPath: "\(fixture.support)/cache/Remote")
            server.reads.shut()
        }

        let (_, client) = try await start { $0.runningItems = 1 }
        if !keepsCopy {
            try await waitUntil { [server] in server.reads.waiterCount > 0 }
            #expect(try await items(of: job, client).allSatisfy { $0.state != .running && !$0.state.isTerminal })
            // The only ordinary slot is free.
            let other = try await client.submit(smallCopy("other"))
            try await client.wait(for: other, .completed)
            server.reads.open()
        }
        let ended = try await client.wait(for: job, .completed, .completedWithErrors, .failed)
        #expect(ended.counters.itemsDone == 4)
        try await expectCopies(in: .named("out"))
        #expect(server.downloads(of: "a.tar") == (keepsCopy ? 1 : 2))
    }

    // MARK: What cannot be opened

    /// Either the lister is the first to need the archive, or the items are known from an earlier engine.
    @Test(arguments: [true, false])
    func aMissingContainerFailsTheWholeJob(isListed: Bool) async throws {
        let content = tar(Self.small)
        let archive = server.archive("a.tar")
        var job: JobID?
        if isListed {
            _ = try await remoteArchive("a.tar", content)
            job = try await interruptedCopy(from: archive)
            try await server.files.remove(.named("a.tar"))
        } else {
            try await server.files.createDirectory(.named("out"))
        }
        let before = server.looks(at: "a.tar")

        let (_, client) = try await start()
        let id: JobID
        if let job {
            id = job
        } else {
            id = try await client.submit(copy(Self.small.map(\.0), from: archive, to: server.location("out")))
        }
        let ended = try await client.wait(for: id, .failed)
        #expect(ended.summary?.frequentErrors.map(\.error) == [.notFound(.named("a.tar"))])
        // A job whose sources could not be looked at has no items: the error is its own.
        let errors = try await items(of: id, client).map(\.lastError)
        #expect(errors == Array(repeating: .notFound(.named("a.tar")), count: isListed ? 4 : 0))
        #expect(server.looks(at: "a.tar") == before + 1)
        #expect(
            await client.ask(.list(Location(fileSystem: archive, path: .root), cursor: nil))
                == .failure(.notFound(.named("a.tar"))))

        _ = try await remoteArchive("a.tar", content)
        #expect(await client.ask(.retryFailed(id)) == .done)
        try await client.wait(for: id, .completed)
        try await expectCopies(in: .named("out"))
    }

    @Test func aFailureThatPassesIsTriedOnceMore() async throws {
        let (_, client) = try await start(clock: .fast)
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        server.failures.withLock { $0 = [.timedOut] }
        let job = try await client.submit(copy(Self.small.map(\.0), from: archive, to: try makeFolder("to")))
        let ended = try await client.wait(for: job, .completed, .completedWithErrors, .failed)
        #expect(ended.counters.itemsDone == 4)
        #expect(server.downloads(of: "a.tar") == 1)
    }

    @Test(arguments: [true, false])
    func aFailureThatStaysEndsTheJob(isListed: Bool) async throws {
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        let job = isListed ? try await interruptedCopy(from: archive) : nil
        let before = server.looks(at: "a.tar")
        server.failures.withLock { $0 = Array(repeating: .timedOut, count: 100) }

        let (_, client) = try await start(clock: .fast)
        let id: JobID
        if let job {
            id = job
        } else {
            id = try await client.submit(copy(Self.small.map(\.0), from: archive, to: try makeFolder("to")))
        }
        let ended = try await client.wait(for: id, .failed)
        #expect(ended.summary?.frequentErrors.map(\.error) == [.timedOut])
        if isListed { #expect(ended.counters.itemsFailed == 4) }
        #expect(server.looks(at: "a.tar") == before + 2)
    }

    @Test func aFolderInARemoteArchiveIsRefused() async throws {
        let (_, client) = try await start()
        let archive = server.archive("a.tar")
        let new = JobSpec(operation: .makeDirectory(at: Location(fileSystem: archive, path: .named("new"))))
        #expect(try await errors(of: new, client) == [.notFound(.named("a.tar"))])
        #expect(server.downloads(of: "a.tar") == 0)

        _ = try await remoteArchive("a.tar", tar(Self.small))
        _ = try await list(archive, client)
        #expect(try await errors(of: new, client) == [.readOnly])
        #expect(server.downloads(of: "a.tar") == 1)
    }

    @Test func aLostConnectionIsWaitedFor() async throws {
        let (engine, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        server.looks.shut()
        server.failures.withLock { $0 = [.connectionLost] }
        let job = try await client.submit(copy(Self.small.map(\.0), from: archive, to: try makeFolder("to")))
        try await waitUntil { [server] in server.looks.waiterCount > 0 }

        server.connects.shut()
        server.loss.open()
        let connection = FileSystemID.connection(server.spec.id)
        try await waitUntil { !engine.pools.status(of: connection).isConnected }
        server.looks.open()
        // The attempt to connect again runs, and the opening has ended.
        try await waitUntil { [server] in
            server.connects.waiterCount > 0 && server.failures.withLock { $0.isEmpty }
        }
        #expect(try await client.job(job).state == .queued)
        #expect(server.downloads(of: "a.tar") == 0)

        server.connects.open()
        try await client.wait(for: job, .completed)
        #expect(server.downloads(of: "a.tar") == 1)
    }

    /// The download is shown in the queue, where it can be cancelled. Nothing fetches the archive again by itself then.
    @Test func aCancelledDownloadEndsTheJobThatWaitsForIt() async throws {
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        let job = try await interruptedCopy(from: archive)
        try FileManager.default.removeItem(atPath: "\(fixture.support)/cache/Remote")
        server.reads.shut()

        let (_, client) = try await start()
        try await waitUntil { [server] in server.reads.waiterCount > 0 }
        let download = try #require(try await client.jobs().first { $0.state == .running })
        #expect(await client.ask(.cancel(download.id)) == .done)
        try await client.wait(for: job, .failed)
        #expect(
            try await items(of: job, client).map(\.lastError) == Array(repeating: .cancelled, count: Self.small.count))
        #expect(server.downloads(of: "a.tar") == 2)

        server.reads.open()
        #expect(await client.ask(.retryFailed(job)) == .done)
        try await client.wait(for: job, .completed)
        try await expectCopies(in: .named("out"))
        #expect(server.downloads(of: "a.tar") == 3)
    }

    /// A listing has to look at the server first, and a job does not.
    @Test func withoutTheConnectionAnOpenArchiveServesJobsButNoListing() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        _ = try await list(archive, client)
        #expect(await client.ask(.disconnect(server.spec.id)) == .done)

        #expect(
            await client.ask(.list(Location(fileSystem: archive, path: .root), cursor: nil))
                == .failure(.connectionLost))
        let job = try await client.submit(copy(["three"], from: archive, to: try makeFolder("to")))
        try await client.wait(for: job, .completed)
        #expect(try content(of: files.appending(path: "to")) == ["three": Data("333".utf8)])
        #expect(server.downloads(of: "a.tar") == 1)
    }

    /// All items get the recorded failure, so nothing but these two may ask the server again.
    @Test func aFailureStaysUntilTheConnectionComesBackOrTheJobEnds() async throws {
        let fetches = Recorder<Location>()
        let (isConnected, isNamed) = (Flag(), Flag())
        let container = server.location("a.tar")
        let archive = server.archive("a.tar")
        let pool = ArchivePool(
            clock: .system, indexDirectory: { nil }, isConnected: { [isConnected] _ in isConnected.value })
        pool.observe(
            ArchivePool.Surroundings(
                fetch: { container in
                    fetches.append(container)
                    throw VFSError.notFound(container.path)
                }, jobFileSystems: { [isNamed] in isNamed.value ? [archive] : [] }))
        func expect(_ count: Int) async throws {
            try await waitUntil { pool.status(of: container).isConnected }
            for _ in 0..<5 { pool.update() }
            #expect(throws: VFSError.notFound(.named("a.tar"))) { try pool.readySession(container) }
            #expect(fetches.values.count == count)
        }

        isNamed.value = true
        pool.update()
        #expect(fetches.values.isEmpty && !pool.status(of: container).isConnected)
        isConnected.value = true
        pool.update()
        try await expect(1)

        isConnected.value = false
        pool.update()
        try await expect(1)
        isConnected.value = true
        pool.update()
        try await expect(2)

        isNamed.value = false
        pool.update()
        #expect(!pool.status(of: container).isConnected)
        isNamed.value = true
        pool.update()
        try await expect(3)

        await pool.beginShutdown()()
        isNamed.value = false
        pool.update()
        isNamed.value = true
        pool.update()
        #expect(!pool.status(of: container).isConnected && fetches.values.count == 3)
    }

    // MARK: Requests that are cancelled

    @Test func aCancelledListingEndsTheDownload() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        server.reads.shut()
        let request = client.post(.list(Location(fileSystem: archive, path: .root), cursor: nil))
        try await waitUntil { [server] in server.reads.waiterCount > 0 }
        client.post(.cancelRequest(request.id))

        #expect(await request.reply == .failure(.cancelled))
        try await waitUntil { cachedFiles.isEmpty }
        try await client.waitForJobs { $0.allSatisfy(\.state.isTerminal) }
    }

    @Test func theOtherRequestGetsTheArchive() async throws {
        let (engine, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        let root = Location(fileSystem: archive, path: .root)
        server.reads.shut()
        let first = client.post(.list(root, cursor: nil))
        try await waitUntil { [server] in server.reads.waiterCount > 0 }
        let second = client.post(.capabilities(root))
        try await waitUntil { engine.archives.waitingRequests == 2 }
        client.post(.cancelRequest(first.id))
        #expect(await first.reply == .failure(.cancelled))

        server.reads.open()
        #expect(await second.reply == .capabilities(ArchiveFS.capabilities))
        #expect(server.downloads(of: "a.tar") == 1)
    }

    @Test func aShutdownEndsTheOpening() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", tar(Self.small))
        server.looks.shut()
        let request = client.post(.list(Location(fileSystem: archive, path: .root), cursor: nil))
        try await waitUntil { [server] in server.looks.waiterCount > 0 }
        #expect(await client.ask(.prepareShutdown) == .done)
        #expect(await request.reply == .failure(.cancelled))
        #expect(server.looks.waiterCount == 0)
        #expect(
            await client.ask(.list(Location(fileSystem: archive, path: .root), cursor: nil))
                == .failure(.cancelled))
    }

    /// The pool and the engine hold each other only weakly.
    @Test func anEngineWithOpenArchivesIsReleased() async throws {
        weak var released: Engine?
        do {
            let (engine, client) = try await start()
            released = engine
            _ = try await list(remoteArchive("a.tar", tar(Self.small)), client)
            _ = try await list(localArchive("b.tar", tar(Self.small)), client)
            #expect(await client.ask(.prepareShutdown) == .done)
            client.session.end()
        }
        try await waitUntil { [released = Weak(released)] in released.value == nil }
    }

    // MARK: Who needs each name once

    private func repeating() -> Data {
        tar([("again", "1")] + (0..<1_200).map { ("filler-\($0)", "1") } + [("again", "22")])
    }

    @Test func aMeasurementCountsARepeatedNameOnce() async throws {
        let (_, client) = try await start()
        let archive = try localArchive("a.tar", repeating())
        #expect(
            await client.ask(.measureTree(Location(fileSystem: archive, path: .root)))
                == .treeSize(TreeSize(bytes: 1_202, items: 1_201, unreadableDirectories: 0)))
    }

    /// `SyncEngine` also drops repeats itself, so this holds with either session.
    @Test func aComparisonCountsARepeatedNameOnce() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.tar", repeating())
        let spec = SyncSpec(left: Location(fileSystem: archive, path: .root), right: try makeFolder("right"))
        guard case .syncPlan(let plan) = await client.ask(.syncCompare(spec)) else {
            Issue.record("No plan")
            return
        }
        #expect(plan.counts == SyncPlan.Counts(copy: 1_201, bytesToCopy: 1_202))
    }

    // MARK: Members in the cache

    @Test(arguments: [true, false])
    func aMemberIsFetchedToTheCache(isRemote: Bool) async throws {
        let (_, client) = try await start()
        let content = tar(Self.small)
        let archive = isRemote ? try await remoteArchive("a.tar", content) : try localArchive("a.tar", content)
        let member = Location(fileSystem: archive, path: .named("three"))

        let request = client.post(.fetchToCache(member, purpose: .preview))
        let file = try cachedFile(await request.reply)
        #expect(FileManager.default.contents(atPath: file.path) == Data("333".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        #expect(client.stateChanges.contains { $0.jobID == request.id })
        #expect(try await !client.jobs().contains { $0.id == request.id })

        let second = client.post(.fetchToCache(member, purpose: .preview))
        #expect(try cachedFile(await second.reply) == file)
        #expect(!client.stateChanges.contains { $0.jobID == second.id })

        #expect(await client.ask(.removeFromCache(member, purpose: .preview, discardingChanges: false)) == .done)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: The password

    @Test func aCopyOfSeveralEntriesAsksForThePasswordOnce() async throws {
        let (_, client) = try await start()
        let archive = try await remoteArchive("a.zip", Fixtures.data("archives/unreadable-link.zip"))
        let job = try await client.submit(copy(["before", "after"], from: archive, to: try makeFolder("to")))

        let question = await client.app.nextQuestion()
        guard case .needCredential(let request) = question.request else {
            Issue.record("Another question")
            return
        }
        #expect(request.kind == .archivePassword && request.fileSystem == archive)
        try client.app.answer(question.id, CredentialReply.secret(Secret(bytes: "password".utf8)))
        try await client.wait(for: job, .completed)
        #expect(Set(try content(of: files.appending(path: "to")).keys) == ["before", "after"])
        #expect(client.app.log.values.count(where: \.isRequest) == 1)
    }

    /// The queue does not take it for an error of a connection, which it would try again.
    @Test func aWrongPasswordIsAskedForThreeTimesOnly() async throws {
        let (_, client) = try await start(clock: .fast)
        let archive = try localArchive("a.zip", Fixtures.data("archives/unreadable-link.zip"))
        let job = try await client.submit(copy(["before"], from: archive, to: try makeFolder("to")))
        for _ in 0..<3 {
            let question = await client.app.nextQuestion()
            try client.app.answer(question.id, CredentialReply.secret(Secret(bytes: "wrong".utf8)))
        }
        try await client.wait(for: job, .failed)
        let errors = try await items(of: job, client).map(\.lastError)
        #expect(errors == [.authenticationFailed(reason: "Wrong password for the archive")])
        #expect(client.app.log.values.count(where: \.isRequest) == 3)
    }

    /// The last one that said hello, as long as it is there.
    @Test func theAppThatIsThereIsAsked() async throws {
        let (engine, first) = try await start()
        let second = Client(engine)
        second.post(.hello(fixture.hello()))
        let archive = try localArchive("a.zip", Fixtures.data("archives/encrypted-links.zip"))
        let job = try await first.submit(copy(["file"], from: archive, to: try makeFolder("to")))
        let question = await second.app.nextQuestion()
        try second.app.answer(question.id, CredentialReply.cancelled)
        try await first.wait(for: job, .failed)
        #expect(try await items(of: job, first).map(\.lastError) == [.cancelled])

        second.session.end()
        #expect(await first.ask(.retryFailed(job)) == .done)
        let again = await first.app.nextQuestion()
        try first.app.answer(again.id, CredentialReply.secret(Secret(bytes: "password".utf8)))
        try await first.wait(for: job, .completed)
    }

    // MARK: The pool

    @Test func anArchiveInsideAnArchiveIsRefused() async throws {
        let (_, client) = try await start()
        let outer = try await remoteArchive("a.tar", tar([("inner.tar", "no matter")]))
        let inner = FileSystemID.archive(container: Location(fileSystem: outer, path: .named("inner.tar")))
        let refusal = VFSError.unsupported(operation: "open an archive inside an archive")
        #expect(
            await client.ask(.list(Location(fileSystem: inner, path: .root), cursor: nil)) == .failure(refusal))
        #expect(
            await client.ask(.stat(Location(fileSystem: inner, path: .root), followSymlinks: true))
                == .failure(refusal))
        let job = try await client.submit(copy(["x"], from: inner, to: makeFolder("to")))
        #expect(try await client.wait(for: job, .failed).summary?.frequentErrors.map(\.error) == [refusal])
        #expect(server.looks(at: "a.tar") == 0)
    }

    @Test func theArchivesThatWereNotUsedForLongestAreDropped() async throws {
        let (engine, client) = try await start()
        var archives: [FileSystemID] = []
        for number in 0..<6 { archives.append(try await remoteArchive("\(number).tar", tar(Self.small))) }
        try await server.files.createDirectory(.named("out"))

        // A job that does not end names the first one.
        server.writes.shut()
        let job = try await client.submit(copy(["one"], from: archives[0], to: server.location("out")))
        try await waitUntil { [server] in server.writes.waiterCount > 0 }
        for archive in archives[1...4] { _ = try await list(archive, client) }
        #expect(archives[0...4].allSatisfy { isOpen($0, engine) })
        // The second has been used again, so the third goes.
        _ = try await list(archives[1], client)
        _ = try await list(archives[5], client)
        // The request is answered before the pool looks for what it can drop.
        try await waitUntil { [archives] in
            archives.map { isOpen($0, engine) } == [true, true, false, true, true, true]
        }
        server.writes.open()
        try await client.wait(for: job, .completed)
    }

    @Test func theStatusSaysWhatTheArchiveCanDo() async throws {
        let (engine, client) = try await start()
        let remote = try await remoteArchive("a.tar", tar(Self.small))
        let local = try localArchive("b.tar", tar(Self.small))
        #expect(!isOpen(remote, engine))
        _ = try await list(remote, client)
        let sessions = EngineSessions(pools: engine.pools, archives: engine.archives)
        for archive in [remote, local] {
            let reply = await client.ask(.capabilities(Location(fileSystem: archive, path: .root)))
            guard case .capabilities(let capabilities) = reply else { throw Client.Unexpected(reply: reply) }
            #expect(
                sessions.status(of: archive)
                    == SessionStatus(
                        isConnected: true, transferSlots: capabilities.maxConcurrentOperations,
                        canResumeRead: capabilities.resumeRead, canResumeWrite: capabilities.resumeWrite,
                        canRemoveMany: capabilities.bulkRemove,
                        doesOneThingAtATime: capabilities.doesOneThingAtATime))
        }
    }
}

// MARK: - The server

/// A server in memory, which outlives its sessions and the engines.
private final class Server: Sendable {
    private let settings = Mutex(ConnectionSpec(protocol: .sftp, host: "example.org"))
    let files: InMemoryFileSystem
    private let recorded: RecordingFileSystem

    /// What the reads and writes of all files wait at, and each `stat` of an archive.
    let reads = Gate.opened
    let writes = Gate.opened
    let looks = Gate.opened
    let connects = Gate.opened
    /// Opens when the connection is lost.
    let loss = Gate()
    /// Of the next `stat` calls of archives.
    let failures: Mutex<[VFSError]>
    let hasDates: Mutex<Bool>

    init() {
        let id = settings.withLock { $0.id }
        files = InMemoryFileSystem(id: .connection(id))
        recorded = RecordingFileSystem(files)
        failures = Mutex([])
        hasDates = Mutex(true)
    }

    var spec: ConnectionSpec { settings.withLock { $0 } }
    func setTransferSessions(_ count: Int) { settings.withLock { $0.maxTransferSessions = count } }

    func location(_ name: String) -> Location { Location(fileSystem: files.id, path: .named(name)) }
    func archive(_ name: String) -> FileSystemID { .archive(container: location(name)) }

    func downloads(of name: String) -> Int { recorded.calls(.openRead).count { $0.paths == [.named(name)] } }
    func looks(at name: String) -> Int { recorded.calls(.stat).count { $0.paths == [.named(name)] } }

    func session() -> any FileSystem {
        var files = recorded
        files.before = { [self] call in
            guard call.operation == .stat, call.paths.first?.components.last?.display.hasSuffix(".tar") == true
            else { return }
            try await looks.wait()
            if let error = failures.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw error }
        }
        files.stated = { [self] _, entry in
            hasDates.withLock { $0 }
                ? entry
                : Entry(
                    name: entry.name, kind: entry.kind, size: entry.size, isHidden: entry.isHidden,
                    backendSpecific: entry.backendSpecific)
        }
        return FaultyFileSystem(files, faults: [.delay(.read, by: .zero), .delay(.write, by: .seconds(1))]) {
            [self] time in try await (time == .zero ? reads : writes).wait()
        }
    }
}

private struct Link: BackendLink {
    let server: Server

    func connect(prompts: ConnectionPrompts) async throws {
        try await server.connects.wait()
        server.loss.shut()
    }

    func openSession() async throws -> BackendSession { BackendSession(fileSystem: server.session(), close: {}) }

    func waitForLoss() async -> VFSError {
        try? await server.loss.wait()
        return .connectionLost
    }

    func close() async {}
}

private final class Flag: Sendable {
    private let state = Mutex(false)

    var value: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

private struct Weak: @unchecked Sendable {
    weak var value: Engine?

    init(_ value: Engine?) { self.value = value }
}

extension EngineClock {
    /// Twenty times as fast as the real one.
    fileprivate static let fast = EngineClock(
        now: { EngineClock.system.now() * 20 }, sleep: { try await EngineClock.system.sleep($0 / 20) },
        date: EngineClock.system.date)
}

/// A tar of files, whose names may come more than once.
private func tar(_ files: [(String, String)]) -> Data {
    var archive = Data()
    for (name, content) in files {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8)
        }
        func octal(_ number: Int, digits: Int) -> String {
            let text = String(number, radix: 8)
            return String(repeating: "0", count: digits - text.count) + text
        }
        put(name, at: 0)
        for (number, offset) in [(0o644, 100), (0, 108), (0, 116)] { put(octal(number, digits: 7), at: offset) }
        for (number, offset) in [(content.utf8.count, 124), (1_500_000_001, 136)] {
            put(octal(number, digits: 11), at: offset)
        }
        put("        0", at: 148)
        put("ustar", at: 257)
        put("00", at: 263)
        put(octal(header.reduce(0) { $0 + Int($1) }, digits: 6) + "\0 ", at: 148)
        archive += Data(header) + Data(content.utf8)
        archive += Data(count: (512 - content.utf8.count % 512) % 512)
    }
    return archive + Data(count: 1_024)
}
