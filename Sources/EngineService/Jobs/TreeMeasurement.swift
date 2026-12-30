import EngineProtocol
import TransferEngine
import VFS

/// Walks a tree for `measureTree` (transfers.md section 23.1). It is no job.
struct TreeMeasurement: Sendable {
    private let interval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(
        interval: Duration = .milliseconds(250),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.interval = interval
        self.now = now
    }

    /// `onProgress` gets the size so far: at once after the first batch, then at most once per `interval` and only if it
    /// has changed. Symbolic links are never followed. A directory below `path` that cannot be listed is counted and
    /// left; an error of `path` itself or of the connection is thrown.
    func size(
        of path: VFSPath, on fileSystem: any FileSystem, onProgress: @Sendable (TreeSize) -> Void
    ) async throws -> TreeSize {
        let root = try await fileSystem.stat(path, followSymlinks: false)
        var size = TreeSize(bytes: 0, items: 0, unreadableDirectories: 0)
        guard root.kind == .directory else {
            size.add(root)
            return size
        }
        var pending = [path]
        var sent: (size: TreeSize, at: ContinuousClock.Instant)?
        while let directory = pending.popLast() {
            try Task.checkCancellation()
            do {
                for try await batch in fileSystem.list(directory) {
                    try Task.checkCancellation()
                    if batch.isEmpty { continue }
                    for entry in batch {
                        size.add(entry)
                        guard entry.kind == .directory else { continue }
                        // A server can send a name that no path can hold.
                        if let child = try? directory.appending(entry.name) {
                            pending.append(child)
                        } else {
                            size.unreadableDirectories += 1
                        }
                    }
                    let time = now()
                    if sent.map({ time - $0.at >= interval && size != $0.size }) ?? true {
                        onProgress(size)
                        sent = (size, time)
                    }
                }
                // The stream of a cancelled task ends without an error.
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                guard directory != path, let error = error as? VFSError, !error.isInterruption else { throw error }
                size.unreadableDirectories += 1
            }
        }
        return size
    }
}

extension TreeSize {
    /// Only files have bytes, as in transfers.md section 2.3. A server can send any size, so the sum is clamped.
    fileprivate mutating func add(_ entry: Entry) {
        items += 1
        guard entry.kind == .file else { return }
        let (sum, overflows) = bytes.addingReportingOverflow(entry.size ?? 0)
        bytes = overflows ? .max : sum
    }
}
