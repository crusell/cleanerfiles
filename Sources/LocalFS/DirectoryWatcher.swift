#if canImport(Darwin)
    import CoreServices
    import Dispatch
    import VFS

    /// What a watcher says about its directory, ordered by strength.
    public enum DirectoryChange: Int, Sendable, Comparable {
        /// Something in the directory has changed. An incremental refresh is enough.
        case changed
        /// The system has lost events.
        case needsFullListing
        /// The directory was moved, renamed or deleted. This is the last change of a watcher.
        case rootChanged

        public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
    }

    /// Watches one local directory, but not the directories in it (`local-files.md` section 4).
    ///
    /// It watches from the moment `init` returns until `changes` ends, its consumer is cancelled or the watcher is
    /// dropped. An unmount of the volume does not end it and may not be reported at all: `VolumeList` tells of that.
    public struct DirectoryWatcher: Sendable {
        /// At most one change every 0.25 s, for one consumer. While the consumer is busy, only the strongest one waits.
        public let changes: AsyncStream<DirectoryChange>

        /// FSEvents does not see what other computers change on a network volume, so there the watcher also reports a
        /// change every 10 s.
        public init(_ directory: VFSPath) async throws {
            let isLocal = try await BlockingQueue().run { try VolumeFacts(path: directory).isLocal }
            try await self.init(directory, pollingEvery: Self.pollingInterval(isLocal: isLocal))
        }

        static func pollingInterval(isLocal: Bool) -> Duration? { isLocal ? nil : .seconds(10) }

        /// For tests: `onDeliver` is called for each change that leaves the coalescer, and `onTeardown` when the event
        /// stream has released its context.
        init(
            _ directory: VFSPath, pollingEvery interval: Duration?,
            onDeliver: (@Sendable (DirectoryChange) -> Void)? = nil, onTeardown: (@Sendable () -> Void)? = nil
        ) async throws {
            let (changes, continuation) = AsyncStream.makeStream(
                of: DirectoryChange.self, bufferingPolicy: .bufferingNewest(1))
            let source = EventSource(continuation, onDeliver: onDeliver, onTeardown: onTeardown)
            // The handler and the source hold each other until the stream ends, which removes the handler.
            continuation.onTermination = { _ in source.stop() }
            try await BlockingQueue().run { try source.start(directory, pollingEvery: interval) }
            self.changes = changes
        }
    }

    /// The meaning of one event for the watched directory. Paths are compared as bytes, without a trailing slash.
    func directoryChange(
        _ path: [UInt8], flags: FSEventStreamEventFlags, watched: [UInt8]
    ) -> DirectoryChange? {
        func has(_ flag: Int) -> Bool { flags & FSEventStreamEventFlags(flag) != 0 }
        let slash = UInt8(ascii: "/")
        let path = path.last == slash ? path.dropLast() : path[...]
        let watched = watched.last == slash ? watched.dropLast() : watched[...]
        if has(kFSEventStreamEventFlagRootChanged) { return .rootChanged }
        // Always set together with "user dropped" and "kernel dropped".
        if has(kFSEventStreamEventFlagMustScanSubDirs) {
            return path == watched || watched.starts(with: path + [slash]) ? .needsFullListing : nil
        }
        return path == watched ? .changed : nil
    }

    /// Lets the first change through at once and joins later ones, because FSEvents makes many calls in a burst
    /// whatever its latency is.
    struct ChangeCoalescer {
        private static let interval = Duration.milliseconds(250)
        private var pending: DirectoryChange?
        private var last: (change: DirectoryChange, instant: ContinuousClock.Instant)?

        /// When the pending change can be taken. nil when there is none, or when it can be taken at any time.
        var due: ContinuousClock.Instant? {
            pending == nil ? nil : last.map { $0.instant + Self.interval }
        }

        mutating func add(_ change: DirectoryChange) {
            guard last?.change != .rootChanged else { return }
            pending = max(pending ?? change, change)
        }

        /// The change to deliver now, if there is one.
        mutating func take(at now: ContinuousClock.Instant) -> DirectoryChange? {
            guard let change = pending, due.map({ $0 <= now }) ?? true else { return nil }
            pending = nil
            last = (change, now)
            return change
        }
    }

    extension AsyncStream<DirectoryChange>.Continuation {
        /// For a buffer of one element: a weaker change does not replace a stronger one that waits.
        func yieldKeepingStrongest(_ change: DirectoryChange) {
            if case .dropped(let waiting) = yield(change), waiting > change { yield(waiting) }
        }
    }

    /// The context of the event stream, which holds it until the stream is released.
    // @unchecked is safe because the mutable state is used only on the serial queue.
    private final class EventSource: @unchecked Sendable {
        private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.localfs.events")
        private let continuation: AsyncStream<DirectoryChange>.Continuation
        private let onDeliver: (@Sendable (DirectoryChange) -> Void)?
        private let onTeardown: (@Sendable () -> Void)?

        private var watched: [UInt8] = []
        private var stream: FSEventStreamRef?
        private var pollTimer: (any DispatchSourceTimer)?
        private var coalescer = ChangeCoalescer()
        private var isDeliveryScheduled = false

        init(
            _ continuation: AsyncStream<DirectoryChange>.Continuation,
            onDeliver: (@Sendable (DirectoryChange) -> Void)?, onTeardown: (@Sendable () -> Void)?
        ) {
            self.continuation = continuation
            self.onDeliver = onDeliver
            self.onTeardown = onTeardown
        }

        deinit { onTeardown?() }

        /// Blocks.
        func start(_ directory: VFSPath, pollingEvery interval: Duration?) throws {
            let path = try canonicalPath(directory)
            try queue.sync {
                watched = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                stream = try startedStream(path)
                if let interval {
                    let timer = DispatchSource.makeTimerSource(queue: queue)
                    timer.setEventHandler { [weak self] in self?.receive(.changed) }
                    timer.schedule(deadline: .now() + interval.dispatchInterval, repeating: interval.dispatchInterval)
                    timer.activate()
                    pollTimer = timer
                }
            }
        }

        /// Can be called more than once and on any thread.
        func stop() {
            queue.async { [self] in
                pollTimer?.cancel()
                pollTimer = nil
                guard let stream else { return }
                self.stream = nil
                // On the queue of the stream, so no callback runs now, and none comes after this.
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }

        private func startedStream(_ path: [CChar]) throws -> FSEventStreamRef {
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                retain: { info in
                    _ = Unmanaged<EventSource>.fromOpaque(info!).retain()
                    return info
                },
                release: { Unmanaged<EventSource>.fromOpaque($0!).release() },
                copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
                let source = Unmanaged<EventSource>.fromOpaque(info!).takeUnretainedValue()
                let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                let changes = (0..<count).compactMap { index in
                    let path = UnsafeRawBufferPointer(start: paths[index], count: strlen(paths[index]))
                    return directoryChange(Array(path), flags: flags[index], watched: source.watched)
                }
                if let strongest = changes.max() { source.receive(strongest) }
            }
            guard let name = CFStringCreateWithFileSystemRepresentation(nil, path),
                let stream = FSEventStreamCreate(
                    nil, callback, &context, [name] as CFArray,
                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25,
                    FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer))
            else { throw VFSError.other(domain: "FSEvents", code: 0, message: "The event stream was not created") }
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                throw VFSError.other(domain: "FSEvents", code: 0, message: "The event stream did not start")
            }
            return stream
        }

        private func receive(_ change: DirectoryChange) {
            coalescer.add(change)
            deliver()
        }

        private func deliver() {
            guard stream != nil else { return }
            let now = ContinuousClock.now
            if let change = coalescer.take(at: now) {
                onDeliver?(change)
                continuation.yieldKeepingStrongest(change)
                // The path is no longer the watched directory.
                if change == .rootChanged { continuation.finish() }
            } else if let due = coalescer.due, !isDeliveryScheduled {
                isDeliveryScheduled = true
                queue.asyncAfter(deadline: .now() + (due - now).dispatchInterval) { [weak self] in
                    self?.isDeliveryScheduled = false
                    self?.deliver()
                }
            }
        }
    }

    /// The path that events carry: without symlinks, in the bytes of the volume. The directory is closed again, so that
    /// a watcher never keeps its volume busy.
    private func canonicalPath(_ directory: VFSPath) throws -> [CChar] {
        let descriptor = try posixCall(directory) { open($0, O_EVTONLY | O_DIRECTORY | O_CLOEXEC) }
        defer { close(descriptor) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        try check(fcntl(descriptor, F_GETPATH, &path), directory)
        return path
    }

    extension Duration {
        fileprivate var dispatchInterval: DispatchTimeInterval {
            .nanoseconds(Int(self / .nanoseconds(1)))
        }
    }
#endif
