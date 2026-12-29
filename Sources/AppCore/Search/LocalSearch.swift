import Foundation
import LocalFS
import Synchronization
import VFS

/// Searches the local volumes: first what Spotlight knows, then, for a name of which it knows nothing that can be shown,
/// the folders themselves (`local-files.md` section 8).
package struct LocalSearch: Sendable {
    /// What the index knows, in batches while it gathers. Ends when gathering is over.
    package typealias Indexed = @Sendable (SearchRequest) -> AsyncStream<[VFSPath]>

    private let fileSystem: any FileSystem
    private let limits: SearchLimits
    private let clock: any Clock<Duration>
    private let indexed: Indexed

    package init(
        fileSystem: any FileSystem, limits: SearchLimits = SearchLimits(),
        clock: any Clock<Duration> = ContinuousClock(), indexed: @escaping Indexed = SpotlightQuery.paths
    ) {
        self.fileSystem = fileSystem
        self.limits = limits
        self.clock = clock
        self.indexed = indexed
    }

    /// Cancelling the reader ends the query and the enumeration.
    package func events(for request: SearchRequest) -> AsyncStream<SearchEvent> {
        let clock = clock  // Swift 6.4 passes a local existential to a generic parameter, but not this property
        return AsyncStream { continuation in
            let delivery = Delivery(continuation, limit: limits.results)
            // Also when the delivery ends itself, so nothing works on after the last event.
            let task = Task { await search(request, delivery, on: clock) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func search<C: Clock>(_ request: SearchRequest, _ delivery: Delivery, on clock: C) async
    where C.Duration == Duration {
        let start = clock.now
        await firstToEnd {
            try await clock.sleep(until: start.advanced(by: limits.gathering), tolerance: nil)
            guard !delivery.stopSilentIndex() else { return }
            try await clock.sleep(until: start.advanced(by: limits.duration), tolerance: nil)
            delivery.end(.incomplete)
        } or: {
            await readIndex(request, delivery)
        }

        switch request.subject {
        case .tag: delivery.end(delivery.index == .stopped ? .incomplete : nil)
        case .name where !delivery.isWaiting: delivery.end()
        case .name(let text, let folder):
            let start = clock.now
            await firstToEnd {
                try await clock.sleep(until: start.advanced(by: limits.duration), tolerance: nil)
                delivery.end(.incomplete)
            } or: {
                await enumerate(folder, for: text, includesHidden: request.includesHidden, delivery)
            }
        }
    }

    /// Runs both and cancels the other when one ends.
    private func firstToEnd(
        _ timer: @escaping @Sendable () async throws -> Void, or work: @escaping @Sendable () async -> Void
    ) async {
        await withTaskGroup { group in
            group.addTask { try? await timer() }
            group.addTask { await work() }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - The index

    /// Reads to the end also after a cancellation, because only asking for the next batch then stops the query.
    private func readIndex(_ request: SearchRequest, _ delivery: Delivery) async {
        var closed: [VFSPath: Bool] = [:]
        // The index gives the real path of the folder, without symbolic links and in the letter case that is stored.
        var roots: [VFSPath] = []
        if case .name(_, let folder) = request.subject { roots = [folder, resolved(folder)] }
        for await paths in indexed(request) where !paths.isEmpty && delivery.trustIndex() {
            // In parts, because a batch of the index can be long and each item is asked about.
            for start in stride(from: 0, to: paths.count, by: 100) {
                var found: [FoundItem] = []
                for path in paths[start..<min(start + 100, paths.count)] where !Task.isCancelled {
                    // What has vanished or cannot be read is left out.
                    guard await isReachable(path, below: roots, request, &closed),
                        let entry = try? await fileSystem.stat(path, followSymlinks: false),
                        request.includesHidden || !entry.isHidden
                    else { continue }
                    found.append(FoundItem(path: path, entry: entry))
                }
                delivery.send(found)
            }
        }
    }

    /// Whether the enumeration would get to the item too: it is below the folder, and not in a package or, unless they
    /// are shown, in a hidden folder. A tag is searched for everywhere, also in the hidden folder of the volumes.
    /// `roots`: the paths of the folder; none for a tag.
    private func isReachable(
        _ path: VFSPath, below roots: [VFSPath], _ request: SearchRequest, _ closed: inout [VFSPath: Bool]
    ) async -> Bool {
        guard let root = roots.first(where: { path.components.starts(with: $0.components) }) else { return true }
        guard path.components.count > root.components.count else { return false }
        var folder = root
        for name in path.components[root.components.count...].dropLast() {
            guard let next = try? folder.appending(name) else { return false }
            folder = next
            if closed[folder] == nil {
                let entry = try? await fileSystem.stat(folder, followSymlinks: false)
                closed[folder] = entry.map { $0.isPackage || $0.isHidden && !request.includesHidden } ?? false
            }
            if closed[folder] == true { return false }
        }
        return true
    }

    // MARK: - The enumeration

    /// Breadth first. Folders that cannot be read are skipped.
    private func enumerate(
        _ root: VFSPath, for text: String, includesHidden: Bool, _ delivery: Delivery
    ) async {
        var folders = [root]
        var next = 0
        var examined = 0
        while next < folders.count, !Task.isCancelled {
            let folder = folders[next]
            next += 1
            do {
                for try await batch in fileSystem.list(folder) {
                    var found: [FoundItem] = []
                    for entry in batch.prefix(limits.entries - examined) where includesHidden || !entry.isHidden {
                        if entry.name.display.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                        {
                            found.append(FoundItem(path: try folder.appending(entry.name), entry: entry))
                        }
                        if entry.kind == .directory, !entry.isPackage {
                            let next = try folder.appending(entry.name)
                            // From the root, what is on the data volume is reached by its ordinary path already.
                            if root != .root || next.typed != "/System/Volumes/Data" { folders.append(next) }
                        }
                    }
                    delivery.send(found)
                    examined += batch.count
                    if examined > limits.entries {
                        delivery.end(.incomplete)
                        return
                    }
                }
            } catch {}
        }
        delivery.end()
    }
}

/// The events of one search. The timer and the work use it at the same time, and the first end is final.
private final class Delivery: Sendable {
    enum Index {
        /// No path has arrived yet.
        case silent
        /// A path has arrived in time, so the index may go on.
        case trusted
        /// The time for the first path has passed.
        case stopped
    }

    private struct State {
        var index = Index.silent
        var count = 0
        var isEnded = false
    }

    private let state = Mutex(State())
    private let continuation: AsyncStream<SearchEvent>.Continuation
    private let limit: Int

    init(_ continuation: AsyncStream<SearchEvent>.Continuation, limit: Int) {
        self.continuation = continuation
        self.limit = limit
    }

    var index: Index { state.withLock { $0.index } }

    /// Whether nothing has been found and the search goes on.
    var isWaiting: Bool { state.withLock { !$0.isEnded && $0.count == 0 } }

    /// False when the index has been stopped, so that the path comes too late.
    func trustIndex() -> Bool {
        state.withLock { state in
            if state.index == .silent { state.index = .trusted }
            return state.index == .trusted
        }
    }

    /// False when the index has delivered.
    func stopSilentIndex() -> Bool {
        state.withLock { state in
            if state.index == .silent { state.index = .stopped }
            return state.index == .stopped
        }
    }

    /// Ends the search when there are more items than it may show.
    func send(_ items: [FoundItem]) {
        let isTooMany = state.withLock { state in
            guard !state.isEnded else { return false }
            let shown = items.prefix(limit - state.count)
            if !shown.isEmpty { continuation.yield(.found(Array(shown))) }
            state.count += shown.count
            return shown.count < items.count
        }
        if isTooMany { end(.tooMany(shown: limit)) }
    }

    func end(_ note: SearchNote? = nil) {
        state.withLock { state in
            guard !state.isEnded else { return }
            state.isEnded = true
            if let note { continuation.yield(.note(note)) }
        }
        // Outside the lock, because this cancels the work.
        continuation.finish()
    }
}
