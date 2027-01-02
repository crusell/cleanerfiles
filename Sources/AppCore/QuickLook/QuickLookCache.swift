import EngineProtocol
import Foundation
import Observation
import VFS

/// Gets the files of servers that Quick Look shows from the engine, one at a time (ui.md section 6). All windows share
/// one, as they share the panel.
@MainActor @Observable public final class QuickLookCache: EngineEventReceiver {
    /// An item of a server as the listing has it.
    public struct Item: Hashable, Sendable {
        public let location: Location
        public let kind: Entry.Kind
        /// nil when it is not known, and so for a link, whose own size says nothing of the file.
        public let size: UInt64?
        public let modified: Timestamp?

        package init(_ entry: Entry, at location: Location) {
            self.location = location
            kind = entry.kind
            size = entry.kind == .symlink ? nil : entry.size
            modified = entry.modified
        }
    }

    public enum State: Equatable, Sendable {
        /// It has no content to preview, or nothing is shown.
        case none
        /// Too early to say more.
        case waiting
        /// nil until the engine reports.
        case loading(JobProgress?)
        /// Waits for `download`: the file is large, its size is unknown, or the user has cancelled.
        case notFetched
        /// The connection is closed.
        case offline
        case failed(VFSError)
        case ready(URL)
    }

    private enum Phase {
        case settling, asking
        case fetching(RequestID, isShown: Bool, JobProgress?)
        case failed(VFSError)
    }

    private static let settleTime = Duration.milliseconds(150)
    private static let progressDelay = Duration.milliseconds(200)

    private let engine: JobEngine
    private let connections: ConnectionStates
    private let settings: SettingsModel
    private let clock: any Clock<Duration>
    private let isThere: (URL) -> Bool

    /// What the panel shows now.
    private var current: Item?
    private var phase = Phase.settling
    /// Every file that the engine has given since the panel was opened.
    private var files: [Location: (item: Item, url: URL)] = [:]
    /// Links that lead to folders.
    private var folders: Set<Item> = []
    /// Every file that was asked for since the panel was opened.
    @ObservationIgnored private var requested: Set<Location> = []
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Removes the files of the last time. A new request waits for it, or it could lose its file.
    @ObservationIgnored private var removal: Task<Void, Never>?
    @ObservationIgnored private var wasConnected = false

    package init(
        engine: JobEngine, connections: ConnectionStates, settings: SettingsModel = SettingsModel(),
        clock: any Clock<Duration> = ContinuousClock(),
        isThere: @escaping (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    ) {
        self.engine = engine
        self.connections = connections
        self.settings = settings
        self.clock = clock
        self.isThere = isThere
        followConnections()
    }

    // MARK: What is shown

    /// Of the item that is shown now.
    public var state: State {
        guard let current, hasContent(current) else { return .none }
        if let url = url(of: current) { return .ready(url) }
        if case .fetching(_, let isShown, let progress) = phase { return isShown ? .loading(progress) : .waiting }
        if isOffline(current) { return .offline }
        return switch phase {
        case .settling, .fetching: .waiting
        case .asking: .notFetched
        case .failed(let error): .failed(error)
        }
    }

    /// nil unless it was fetched since the panel was opened and has not changed in the listing.
    public func url(of item: Item) -> URL? {
        files[item.location].flatMap { $0.item == item ? $0.url : nil }
    }

    private func hasContent(_ item: Item) -> Bool { item.kind != .directory && !folders.contains(item) }

    // MARK: What the user does

    /// The panel shows this item now. nil for one that needs no download.
    public func show(_ item: Item?) {
        guard item != current else { return }
        // The engine can have evicted it for another one.
        if let item, let file = files[item.location], !isThere(file.url) { files[item.location] = nil }
        current = item
        start()
    }

    /// Download and Preview, and Try Again.
    public func download() {
        guard let current, hasContent(current), url(of: current) == nil else { return }
        work?.cancel()
        work = Task { await fetch(current) }
    }

    /// Ends the download that runs.
    public func cancel() {
        guard case .fetching = phase else { return }
        work?.cancel()
        phase = .asking
    }

    /// The panel is closed. The engine removes the files.
    public func close() {
        show(nil)
        files = [:]
        folders = []
        guard !requested.isEmpty else { return }
        removal = Task { [removal, requested, engine] in
            await removal?.value
            await withDiscardingTaskGroup { group in
                for file in requested {
                    group.addTask {
                        _ = try? await engine.send(
                            .removeFromCache(file, purpose: .preview, discardingChanges: false))
                    }
                }
            }
        }
        requested = []
    }

    /// For the end of the app. Returns when the engine has removed the files.
    public func end() async {
        close()
        await removal?.value
    }

    // MARK: Fetching

    private func start() {
        work?.cancel()
        work = nil
        phase = .settling
        wasConnected = current.map(isConnected) ?? false
        guard let current, hasContent(current), url(of: current) == nil else { return }
        guard let size = current.size, size <= UInt64(settings.previewLimit) * 1_000_000 else {
            phase = .asking
            return
        }
        work = Task {
            // `connectionsChanged` starts again.
            guard (try? await clock.sleep(for: Self.settleTime)) != nil, isConnected(current) else { return }
            await fetch(current)
        }
    }

    private func fetch(_ item: Item) async {
        guard !Task.isCancelled else { return }
        let id = RequestID()
        phase = .fetching(id, isShown: false, nil)
        let delay = Task {
            guard (try? await clock.sleep(for: Self.progressDelay)) != nil else { return }
            if case .fetching(id, _, let progress) = phase { phase = .fetching(id, isShown: true, progress) }
        }
        defer { delay.cancel() }
        await removal?.value
        guard !Task.isCancelled else { return }
        requested.insert(item.location)
        do {
            let file = try await engine.fetchPreview(item.location, id)
            guard !Task.isCancelled else { return }
            files[item.location] = (item, URL(filePath: file.path, directoryHint: .notDirectory))
            phase = .settling
        } catch {
            // Another item is shown now, or `cancel` has said what comes next.
            guard !Task.isCancelled else { return }
            if case VFSError.isADirectory = error { folders.insert(item) }
            phase = .failed(error as? VFSError ?? .connectionLost)
        }
    }

    public func receive(_ event: EngineEvent) -> Bool {
        guard case .jobProgress(let progress) = event, case .fetching(let id, let isShown, _) = phase,
            progress.jobID == id
        else { return false }
        phase = .fetching(id, isShown: isShown, progress)
        return true
    }

    // MARK: The connection

    private func isConnected(_ item: Item) -> Bool { connections.isConnected(item.location.fileSystem) }

    private func isOffline(_ item: Item) -> Bool {
        guard let connection = item.location.fileSystem.connectionID else { return false }
        return switch connections.states[connection] {
        case .disconnected, nil: true
        case .connecting, .connected, .reconnecting: false
        }
    }

    private func followConnections() {
        track(for: self) {
            _ = connections.states
        } onChange: { cache in
            Task { [weak cache] in
                cache?.followConnections()
                cache?.connectionsChanged()
            }
        }
    }

    /// What the loss of the connection has ended or kept from starting begins when it is back.
    private func connectionsChanged() {
        guard let current else { return }
        let isConnected = isConnected(current)
        defer { wasConnected = isConnected }
        if isOffline(current), case .fetching = phase {
            // The job would wait for a connection that may never come.
            work?.cancel()
            phase = .settling
        }
        guard isConnected, !wasConnected else { return }
        switch phase {
        case .settling, .failed(.connectionLost): start()
        case .asking, .fetching, .failed: break
        }
    }
}
