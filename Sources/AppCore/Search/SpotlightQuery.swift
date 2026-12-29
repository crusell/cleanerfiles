import Diagnostics
import Foundation
import LocalFS
import VFS

/// Asks Spotlight. The query runs on a queue of its own, never on the main actor.
package enum SpotlightQuery {
    /// Ends when gathering is over, and at once without a path when the query cannot start.
    package static func paths(_ request: SearchRequest) -> AsyncStream<[VFSPath]> {
        AsyncStream { continuation in
            let query = RunningQuery(request, continuation)
            continuation.onTermination = { _ in query.stop() }
            query.start()
        }
    }

    /// The text is an argument, never part of the format.
    package static func predicate(for request: SearchRequest) -> NSPredicate {
        switch request.subject {
        case .name(let text, _): NSPredicate(format: "kMDItemFSName CONTAINS[cd] %@", text)
        case .tag(let tag): NSPredicate(format: "kMDItemUserTags == %@", tag)
        }
    }

    /// Empty when the folder has no URL.
    package static func scopes(for request: SearchRequest) -> [Any] {
        switch request.subject {
        case .name(_, let folder): fileURL(folder).map { [$0] } ?? []
        case .tag: [NSMetadataQueryIndexedLocalComputerScope]
        }
    }
}

/// @unchecked is safe because the query and the mutable state are used only on the serial queue once `init` is over.
private final class RunningQuery: @unchecked Sendable {
    private let queue = OperationQueue()
    private let query = NSMetadataQuery()
    private let continuation: AsyncStream<[VFSPath]>.Continuation
    private var observers: [any NSObjectProtocol] = []
    private var isStopped = false
    private var deliveredCount = 0

    init(_ request: SearchRequest, _ continuation: AsyncStream<[VFSPath]>.Continuation) {
        self.continuation = continuation
        queue.name = "org.crusell.cleanerfiles.search"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        query.operationQueue = queue
        query.predicate = SpotlightQuery.predicate(for: request)
        query.searchScopes = SpotlightQuery.scopes(for: request)
    }

    func start() {
        queue.addOperation { [self] in
            guard !isStopped else { return }
            observe(.NSMetadataQueryGatheringProgress) { $0.deliver() }
            observe(.NSMetadataQueryDidFinishGathering) {
                $0.deliver()
                $0.continuation.finish()
            }
            // Without a scope the query would search everything.
            guard !query.searchScopes.isEmpty, query.start() else {
                Log(.appCore).error("The Spotlight query did not start")
                continuation.finish()
                return
            }
        }
    }

    /// Called when the stream ends, whoever ends it.
    func stop() {
        queue.addOperation { [self] in
            isStopped = true
            query.stop()
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers = []
        }
    }

    /// The query posts on its operation queue.
    private func observe(_ name: Notification.Name, _ body: @escaping @Sendable (RunningQuery) -> Void) {
        observers.append(
            NotificationCenter.default.addObserver(forName: name, object: query, queue: nil) { [weak self] _ in
                if let self, !isStopped { body(self) }
            })
    }

    /// While the query gathers, new results only follow the earlier ones.
    private func deliver() {
        query.disableUpdates()
        defer { query.enableUpdates() }
        while deliveredCount < query.resultCount {
            let end = min(deliveredCount + 500, query.resultCount)
            let paths = (deliveredCount..<end).compactMap { index -> VFSPath? in
                let item = query.result(at: index) as? NSMetadataItem
                guard let path = item?.value(forAttribute: NSMetadataItemPathKey) as? String else { return nil }
                return try? VFSPath(components: path.utf8.split(separator: 0x2F).map { FileName(raw: Data($0)) })
            }
            deliveredCount = end
            // The reader has what it needs, and the stop waits behind this in the queue.
            if case .terminated = continuation.yield(paths) { return }
        }
    }
}
