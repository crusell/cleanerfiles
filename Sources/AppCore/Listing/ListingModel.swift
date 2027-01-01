import Diagnostics
import EngineProtocol
import Foundation
import VFS

/// Reads a folder and keeps its rows sorted and filtered (ui.md sections 2.2 and 2.6). It is not observable: a view
/// needs every change exactly once and in order, so it consumes `changes`.
///
/// One reader collects the batches and one worker turns them into rows. The worker computes off the main actor and
/// commits on it. A result is dropped when the listing or the arrangement it was made for is no longer the current one.
@MainActor
public final class ListingModel {
    /// Later batches are applied together, at most this often.
    private static let batchInterval = Duration.milliseconds(50)

    public private(set) var state = ListingState.idle
    public private(set) var isRefreshing = false
    public var rows: ListingRows { contents.rows }
    public var entries: [Entry] { rows.entries }
    public var order: [Int32] { rows.order }

    /// Setting a different value sorts and filters the entries again. It never lists the folder again.
    public var arrangement = ListingArrangement() {
        didSet {
            guard arrangement != oldValue else { return }
            if entries.isEmpty {
                contents = ListingContents(arrangement: arrangement)
            } else {
                kick()
            }
        }
    }

    /// For tests: awaited after a result has come back from off the main actor, before it is checked and committed.
    package var beforeCommit: (@MainActor () async -> Void)?

    private let clock: any Clock<Duration>
    private var contents = ListingContents()
    private var source: Source?

    /// Raised when the current listing is over, so that what still comes back from it is recognised.
    private var generation = 0
    private var reader: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var cooldown: Task<Void, Never>?
    /// Entries that have been read and are not in `contents` yet. A refresh collects the whole folder here.
    private var pending: [Entry] = []
    /// The stream has ended, and what it delivered is not completely in `contents` yet.
    private var hasEnded = false
    private var needsRefresh = false

    private var consumers: [Int: AsyncStream<ListingUpdate>.Continuation] = [:]
    private var lastConsumer = 0

    /// Where the rows come from.
    private struct Source {
        let entries: @MainActor () -> AsyncThrowingStream<[Entry], any Error>
        /// Whether reading again after a lost connection would connect again.
        let needsConnection: Bool
    }

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    deinit {
        reader?.cancel()
        worker?.cancel()
        cooldown?.cancel()
        for consumer in consumers.values {
            consumer.finish()
        }
    }

    /// A new unbounded stream on every read, with the changes from now on.
    public var changes: AsyncStream<ListingUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(of: ListingUpdate.self)
        lastConsumer += 1
        let consumer = lastConsumer
        consumers[consumer] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.consumers[consumer] = nil }
        }
        return stream
    }

    // MARK: - Commands

    /// Always starts from scratch.
    public func list(_ directory: VFSPath, on fileSystem: any FileSystem) {
        list(
            Source(
                entries: { fileSystem.list(directory) }, needsConnection: fileSystem.id.connectionID != nil))
    }

    /// Rows that come from elsewhere than one folder. Read again by a refresh or a reload.
    package func list(from stream: @escaping @MainActor () -> AsyncThrowingStream<[Entry], any Error>) {
        list(Source(entries: stream, needsConnection: false))
    }

    private func list(_ source: Source) {
        self.source = source
        restart(as: .loading)
        read()
    }

    /// Reads the folder again and keeps the rows until that is complete. During a read it waits for the end of that one.
    public func refresh() {
        switch state {
        case .idle:
            break
        case .loaded where !isRefreshing:
            isRefreshing = true
            publish(.stateChanged)
            read()
        case .loading, .partial, .loaded:
            needsRefresh = true
        case .error:
            relist()
        case .disconnected:
            // The rows of a lost server stay until it is back, and a refresh, which can come on its own, does not connect
            // again. A local folder is disconnected only by an end of the engine, and no connection reports its return.
            if source?.needsConnection == true { break }
            relist()
        }
    }

    /// The user's own request: a refresh, which also lists a lost server again.
    public func reload() {
        if case .disconnected = state {
            relist()
        } else {
            refresh()
        }
    }

    /// Cancels the read and goes back to idle, without rows.
    public func stop() {
        guard state != .idle else { return }
        source = nil
        restart(as: .idle)
    }

    public func connectionStateChanged(_ connection: ConnectionState) {
        switch (connection, state) {
        case (.disconnected(let reason), .loading), (.disconnected(let reason), .partial),
            (.disconnected(let reason), .loaded), (.disconnected(let reason), .disconnected):
            if state != .disconnected(reason) {
                interrupt(as: .disconnected(reason))
            }
        case (.reconnecting, .loading), (.reconnecting, .partial), (.reconnecting, .loaded):
            interrupt(as: .disconnected(.failed(.connectionLost)))
        case (.connected, .disconnected):
            relist()
        // Its request ended with the old session or with the connection, and no other event starts it again.
        case (.connected, .error(.cancelled)):
            refresh()
        default:
            break
        }
    }

    private func relist() {
        if let source {
            list(source)
        }
    }

    // MARK: - The end of a listing

    /// Leaves the current listing without rows.
    private func restart(as state: ListingState) {
        endGeneration()
        let hadEntries = !entries.isEmpty
        contents = ListingContents(arrangement: arrangement)
        self.state = state
        publish(hadEntries ? .reset : .stateChanged)
    }

    /// Leaves the current listing and keeps its rows.
    private func interrupt(as state: ListingState) {
        endGeneration()
        self.state = state
        publish(.stateChanged)
        kick()  // for an arrangement that is not applied yet
    }

    private func endGeneration() {
        generation += 1
        reader?.cancel()
        reader = nil
        worker?.cancel()
        worker = nil
        cooldown?.cancel()
        cooldown = nil
        pending = []
        hasEnded = false
        needsRefresh = false
        isRefreshing = false
    }

    // MARK: - Reader

    private func read() {
        guard let source else { return }
        let stream = source.entries()
        reader = Task { [weak self, generation] in
            do {
                for try await batch in stream {
                    self?.received(batch, in: generation)
                }
                self?.streamEnded(in: generation)
            } catch {
                self?.streamFailed(error, in: generation)
            }
        }
    }

    private func received(_ batch: [Entry], in generation: Int) {
        guard generation == self.generation, !batch.isEmpty else { return }
        pending += batch
        if !isRefreshing {
            kick()
        }
    }

    /// A cancelled stream ends here too, in an older generation.
    private func streamEnded(in generation: Int) {
        guard generation == self.generation else { return }
        hasEnded = true
        kick()
    }

    private func streamFailed(_ error: any Error, in generation: Int) {
        guard generation == self.generation else { return }
        switch error {
        case let error as VFSError where Self.isConnectionFailure(error):
            interrupt(as: .disconnected(.failed(error)))
        case let error as VFSError:
            interrupt(as: .error(error))
        default:
            let error = error as NSError
            let message = ServerText.cleaned(error.localizedDescription)
            interrupt(as: .error(.other(domain: error.domain, code: error.code, message: message)))
        }
    }

    /// The connection reports these too, and either report can be the first.
    private static func isConnectionFailure(_ error: VFSError) -> Bool {
        switch error {
        case .connectionLost, .hostNotFound, .connectionRefused: true
        default: false
        }
    }

    // MARK: - Worker

    private enum Job {
        case arrange(ListingArrangement)
        case refresh([Entry])
        case append([Entry])
    }

    /// Starts the worker if none runs. It holds the model only while it is on the main actor.
    private func kick() {
        guard worker == nil else { return }
        worker = Task { [weak self, generation] in
            while let (job, contents) = self?.nextJob(in: generation) {
                let result = await Self.run(job, on: contents)
                if let beforeCommit = self?.beforeCommit {
                    await beforeCommit()
                }
                self?.commit(result.contents, result.change, of: job, in: generation)
            }
        }
    }

    /// What to do now, with the contents to do it on. With nothing to do the worker is over, and the next `kick` starts
    /// another.
    private func nextJob(in generation: Int) -> (Job, ListingContents)? {
        guard generation == self.generation else { return nil }
        if arrangement != contents.arrangement {
            return (.arrange(arrangement), contents)
        }
        if isRefreshing, hasEnded {
            return (.refresh(pending), contents)
        }
        if !isRefreshing, !pending.isEmpty, cooldown == nil {
            return (.append(pending), contents)
        }
        if hasEnded, pending.isEmpty {
            hasEnded = false
            state = .loaded
            publish(.stateChanged)
            refreshIfNeeded()
        }
        worker = nil
        return nil
    }

    private static func run(
        _ job: Job, on contents: ListingContents
    ) async -> (contents: ListingContents, change: ListingChange) {
        switch job {
        case .arrange(let arrangement):
            return (await contents.arranged(by: arrangement), .reset)
        case .refresh(let entries):
            return await contents.refreshed(with: entries)
        case .append(let batch):
            let (contents, inserted) = await contents.appending(batch)
            return (contents, inserted.isEmpty ? .stateChanged : .inserted(inserted))
        }
    }

    /// A dropped result loses nothing: its entries are still in `pending`.
    private func commit(_ contents: ListingContents, _ change: ListingChange, of job: Job, in generation: Int) {
        guard generation == self.generation, contents.arrangement == arrangement else { return }
        self.contents = contents
        switch job {
        case .arrange:
            publish(change)
        case .refresh:
            pending = []
            hasEnded = false
            isRefreshing = false
            publish(change)
            refreshIfNeeded()
        case .append(let batch):
            pending.removeFirst(batch.count)
            state = .partial(count: entries.count)
            startCooldown()
            publish(change)
        }
    }

    private func refreshIfNeeded() {
        if needsRefresh {
            needsRefresh = false
            refresh()
        }
    }

    private func startCooldown() {
        cooldown = Task { [weak self, clock] in
            try? await clock.sleep(for: Self.batchInterval)
            // Cancelled means that the listing it belongs to is over.
            guard !Task.isCancelled, let self else { return }
            cooldown = nil
            kick()
        }
    }

    // MARK: - Consumers

    /// Called only when every property has its new value.
    private func publish(_ change: ListingChange) {
        let update = ListingUpdate(change: change, rows: rows, state: state, isRefreshing: isRefreshing)
        for consumer in consumers.values {
            consumer.yield(update)
        }
    }
}
