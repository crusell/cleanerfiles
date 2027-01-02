import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_QuickLookCache {
    private let connection = ConnectionID()
    private let clock = ManualClock()
    private let engine = JobEngineDouble()
    private let connections = ConnectionStates()
    private let cache: QuickLookCache
    private let fetches = Fetches()
    /// The files that the engine has removed by itself.
    private let evicted = Recorder<URL>()

    /// The fetches that wait for the test.
    @MainActor private final class Fetches {
        var waiting: [(file: Location, id: RequestID, reply: CheckedContinuation<CachedFile, any Error>)] = []
        var cancelled: [RequestID] = []
        var count = 0

        func run(_ file: Location, _ id: RequestID) async throws -> CachedFile {
            count += 1
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiting.append((file, id, $0)) }
            } onCancel: {
                Task { @MainActor in
                    self.cancelled.append(id)
                    guard let index = self.waiting.firstIndex(where: { $0.id == id }) else { return }
                    self.waiting.remove(at: index).reply.resume(throwing: VFSError.cancelled)
                }
            }
        }
    }

    init() {
        var jobs = engine.engine
        jobs.fetchPreview = { [fetches] in try await fetches.run($0, $1) }
        cache = QuickLookCache(engine: jobs, connections: connections, clock: clock) { [evicted] in
            !evicted.values.contains($0)
        }
        connections.add(connection)
        _ = connections.change(connection, to: .connected)
    }

    private func location(_ name: String) -> Location {
        Location(fileSystem: .connection(connection), path: try! VFSPath.root.appending(FileName(raw: Data(name.utf8))))
    }

    private func item(
        _ name: String, size: UInt64? = 1_000, modified: Int64 = 1, kind: Entry.Kind = .file
    ) -> QuickLookCache.Item {
        QuickLookCache.Item(
            Entry(
                name: FileName(raw: Data(name.utf8)), kind: kind, size: size,
                modified: Timestamp(seconds: modified, nanoseconds: 0, precision: .second, zoneKnown: true),
                isHidden: false, backendSpecific: [:]),
            at: location(name))
    }

    private func progress(_ id: JobID, _ bytes: UInt64) -> EngineEvent {
        .jobProgress(
            JobProgress(
                jobID: id, bytesDone: bytes, bytesTotal: 1_000, itemsDone: 0, itemsTotal: 1, totalsAreEstimates: false,
                bytesPerSecond: nil, secondsLeft: nil, runningItems: []))
    }

    /// Waits for the 150 ms after a selection, and lets them pass.
    private func settle() async throws {
        try await until { clock.sleeps.contains(.milliseconds(150)) }
        clock.advance(by: .milliseconds(150))
    }

    /// Shows the item and lets the selection settle.
    private func showAndFetch(_ item: QuickLookCache.Item) async throws -> RequestID {
        let count = fetches.count
        cache.show(item)
        try await settle()
        try await until { fetches.count == count + 1 }
        return try #require(fetches.waiting.last).id
    }

    private func finish(_ result: Result<String, VFSError>) throws {
        let fetch = try #require(fetches.waiting.last)
        fetches.waiting.removeLast()
        let snapshot = Snapshot(size: 1_000, modified: nil, etag: nil)
        fetch.reply.resume(with: result.map { CachedFile(path: $0, snapshot: snapshot) }.mapError { $0 })
    }

    private func isReady(_ path: String) -> Bool { cache.state == .ready(URL(filePath: path)) }

    private var removed: [Location] {
        engine.requests.compactMap {
            if case .removeFromCache(let file, .preview, discardingChanges: false) = $0 { file } else { nil }
        }
    }

    @Test("A fetch starts 150 ms after the selection has settled")
    func settling() async throws {
        cache.show(item("a"))
        try await until { clock.sleeps == [.milliseconds(150)] }
        clock.advance(by: .milliseconds(149))
        cache.show(item("b"))
        try await until { clock.sleeps == [.milliseconds(150)] }
        clock.advance(by: .milliseconds(149))
        try await engine.settle()
        #expect(fetches.count == 0)
        #expect(cache.state == .waiting)
        clock.advance(by: .milliseconds(1))
        try await until { fetches.waiting.map(\.file) == [item("b").location] }
        try finish(.success("/cache/b"))
        try await until { isReady("/cache/b") }
    }

    @Test("The progress is that of the job with the id of the request, and is shown after 200 ms")
    func progress() async throws {
        let id = try await showAndFetch(item("a"))
        #expect(!cache.receive(progress(JobID(), 1)))
        #expect(cache.receive(progress(id, 300)))
        #expect(cache.state == .waiting)
        try await until { clock.sleeps.contains(.milliseconds(200)) }
        clock.advance(by: .milliseconds(200))
        try await until { cache.state != .waiting }
        guard case .loading(let shown) = cache.state else {
            Issue.record("\(cache.state)")
            return
        }
        #expect(shown?.bytesDone == 300)
        try finish(.success("/cache/a"))
        try await until { isReady("/cache/a") }
        #expect(!cache.receive(progress(id, 1_000)), "It is over")
    }

    @Test("Another selection cancels the request by its id")
    func anotherSelection() async throws {
        let id = try await showAndFetch(item("a"))
        cache.show(item("b"))
        try await until { fetches.cancelled == [id] }
        #expect(!cache.receive(progress(id, 1)))
        try await engine.settle()
        #expect(cache.state == .waiting, "The end of the old request says nothing of the new item")
    }

    @Test("Cancel ends the download, and the user can start it again")
    func cancel() async throws {
        let id = try await showAndFetch(item("a"))
        cache.cancel()
        try await until { fetches.cancelled == [id] }
        try await engine.settle()
        #expect(cache.state == .notFetched)
        cache.download()
        try await until { fetches.count == 2 }
        try finish(.success("/cache/a"))
        try await until { isReady("/cache/a") }
    }

    @Test("A large file and one of unknown size wait for the user", arguments: [50_000_001, nil] as [UInt64?])
    func large(size: UInt64?) async throws {
        cache.show(item("a", size: size))
        #expect(cache.state == .notFetched)
        clock.advance(by: .seconds(1))
        try await engine.settle()
        #expect(fetches.count == 0)
        cache.download()
        try await until { fetches.count == 1 }
    }

    @Test("50 MB is not too large, and the size of a link is not that of its file")
    func limit() {
        cache.show(item("a", size: 50_000_000))
        #expect(cache.state == .waiting)
        cache.show(item("link", size: 4, kind: .symlink))
        #expect(cache.state == .notFetched)
    }

    @Test("A folder is never fetched, and neither is a link that leads to one, once that is known")
    func folders() async throws {
        cache.show(item("folder", size: nil, kind: .directory))
        #expect(cache.state == .none)
        cache.download()
        let link = item("link", kind: .symlink)
        cache.show(link)
        cache.download()
        try await until { fetches.waiting.map(\.file) == [link.location] }
        try finish(.failure(.isADirectory(link.location.path)))
        try await until { cache.state == .none }
    }

    @Test("A file is fetched once while the panel is open, and again when the listing shows another one")
    func reuse() async throws {
        _ = try await showAndFetch(item("a"))
        try finish(.success("/cache/a"))
        try await until { isReady("/cache/a") }
        cache.show(item("folder", kind: .directory))
        cache.show(item("a"))
        #expect(isReady("/cache/a"))
        _ = try await showAndFetch(item("a", modified: 2))
        #expect(fetches.count == 2)
    }

    @Test("Closing the panel cancels what runs and removes each file, and the next fetch waits for that")
    func close() async throws {
        _ = try await showAndFetch(item("a"))
        try finish(.success("/cache/a"))
        try await until { isReady("/cache/a") }
        let id = try await showAndFetch(item("b"))
        cache.close()
        #expect(cache.state == .none)
        try await until { fetches.cancelled == [id] }

        cache.show(item("a"))
        try await settle()
        try await until { removed.count == 2 }
        for file in removed {
            try await engine.settle()
            #expect(fetches.count == 2, "The engine still removes the files")
            try await engine.next(.removeFromCache(file, purpose: .preview, discardingChanges: false)).reply(.done)
        }
        #expect(Set(removed) == [item("a").location, item("b").location])
        try await until { fetches.count == 3 }
        cache.close()
    }

    @Test("Without a connection nothing is fetched, and the fetch starts when it is there")
    func offline() async throws {
        _ = connections.change(connection, to: .disconnected(.requested))
        try await engine.settle()
        cache.show(item("a"))
        #expect(cache.state == .offline)
        try await until { clock.sleeps == [.milliseconds(150)] }
        clock.advance(by: .milliseconds(150))
        try await engine.settle()
        #expect(fetches.count == 0)
        _ = connections.change(connection, to: .connected)
        try await until { clock.sleeps == [.milliseconds(150)] }
        clock.advance(by: .milliseconds(150))
        try await until { fetches.count == 1 }
    }

    @Test("A download that runs ends with the connection, and starts again with it")
    func disconnected() async throws {
        let id = try await showAndFetch(item("a"))
        _ = connections.change(connection, to: .reconnecting(attempt: 1))
        try await engine.settle()
        #expect(fetches.cancelled.isEmpty, "The engine goes on when it is back")
        _ = connections.change(connection, to: .disconnected(.requested))
        try await until { fetches.cancelled == [id] }
        #expect(cache.state == .offline)
        _ = connections.change(connection, to: .connected)
        try await settle()
        try await until { fetches.count == 2 }
    }

    @Test("A file that the engine has evicted meanwhile is fetched again")
    func evictedFile() async throws {
        _ = try await showAndFetch(item("a"))
        try finish(.success("/cache/a"))
        try await until { isReady("/cache/a") }
        cache.show(item("folder", kind: .directory))
        evicted.append(URL(filePath: "/cache/a"))
        _ = try await showAndFetch(item("a"))
        #expect(fetches.count == 2)
    }

    @Test("A fetch that the connection has lost starts again with it, and another failure waits for the user")
    func failures() async throws {
        _ = try await showAndFetch(item("a"))
        _ = connections.change(connection, to: .reconnecting(attempt: 1))
        try finish(.failure(.connectionLost))
        try await until { cache.state == .failed(.connectionLost) }
        try await engine.settle()
        _ = connections.change(connection, to: .connected)
        try await settle()
        try await until { fetches.count == 2 }
        try finish(.failure(.permissionDenied(location("a").path)))
        try await until { cache.state == .failed(.permissionDenied(location("a").path)) }
        cache.download()
        try await until { fetches.count == 3 }
    }

    @Test("The queue does not show the job, and nobody asks the engine about it")
    func queue() async throws {
        let transfers = TransferQueueModel(engine: engine.engine)
        try await transfers.load([], from: engine)
        let router = EngineEventRouter(connections: connections) { [] }
        router.jobs = transfers
        router.previews = cache
        let id = try await showAndFetch(item("a"))
        router.receive(
            .event(
                .jobStateChanged(
                    JobStateChange(
                        jobID: id, state: .running, pauseReason: nil, counters: transferCounters(),
                        changedDirectories: [], summary: nil, revision: 1, showInQueue: false))))
        router.receive(.event(progress(id, 1)))
        cache.cancel()
        router.receive(.event(progress(id, 2)))
        try await engine.settle()
        #expect(transfers.order.isEmpty)
        #expect(engine.listings == 1, "Only that of the test")
    }
}
