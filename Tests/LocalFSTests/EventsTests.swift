#if canImport(Darwin)
    import CoreServices
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    @Suite(.tags(.unit, .local))
    struct Unit_Local_Events {
        private static let mustScan = kFSEventStreamEventFlagMustScanSubDirs

        @Test(arguments: [
            // The directory itself, with and without the slash that FSEvents adds.
            ("/a/b/", 0, "/a/b", DirectoryChange.changed),
            ("/a/b", 0, "/a/b", .changed),
            ("/a/b", 0, "/a/b/", .changed),
            ("/", 0, "/", .changed),
            // Anything else.
            ("/a/b/c/", 0, "/a/b", nil),
            ("/a/b/c/d/", 0, "/a/b", nil),
            ("/a/bc/", 0, "/a/b", nil),
            ("/a/", 0, "/a/b", nil),
            ("/a/b//", 0, "/a/b", nil),
            ("/c/", 0, "/", nil),
            // Lost events.
            ("/a/b/", mustScan, "/a/b", .needsFullListing),
            ("/a/", mustScan, "/a/b", .needsFullListing),
            ("/", mustScan, "/a/b", .needsFullListing),
            ("/", mustScan, "/", .needsFullListing),
            ("/", mustScan | kFSEventStreamEventFlagUserDropped, "/a/b", .needsFullListing),
            ("/", mustScan | kFSEventStreamEventFlagKernelDropped, "/a/b", .needsFullListing),
            ("/a/b/c/", mustScan, "/a/b", nil),
            ("/a/bc/", mustScan, "/a/b", nil),
            ("/a/", mustScan, "/ab/c", nil),
            // The root.
            ("/a/b", kFSEventStreamEventFlagRootChanged, "/a/b", .rootChanged),
            ("/a/b", kFSEventStreamEventFlagRootChanged | mustScan, "/a/b", .rootChanged),
        ])
        func classification(_ path: String, _ flags: Int, _ watched: String, _ expected: DirectoryChange?) {
            #expect(directoryChange(Array(path.utf8), flags: UInt32(flags), watched: Array(watched.utf8)) == expected)
        }

        /// As a `String`, the two forms of the first name are equal, and the last two names both hold U+FFFD.
        @Test func pathsAreComparedAsBytes() {
            let composed = Array("/\u{e9}".utf8)
            let decomposed = Array("/e\u{301}".utf8)
            #expect(directoryChange(composed, flags: 0, watched: composed) == .changed)
            #expect(directoryChange(composed, flags: 0, watched: decomposed) == nil)
            #expect(directoryChange([0x2F, 0xFF], flags: 0, watched: [0x2F, 0xFF]) == .changed)
            #expect(directoryChange([0x2F, 0xFF], flags: 0, watched: [0x2F, 0xFE]) == nil)
        }

        @Test func onlyVolumesThatAreNotLocalArePolled() {
            #expect(DirectoryWatcher.pollingInterval(isLocal: true) == nil)
            #expect(DirectoryWatcher.pollingInterval(isLocal: false) == .seconds(10))
        }

        @Test func changesAreOrderedByStrength() {
            #expect(DirectoryChange.changed < .needsFullListing)
            #expect(DirectoryChange.needsFullListing < .rootChanged)
        }

        @Test func theFirstChangeIsDeliveredAtOnceAndLaterOnesTogether() {
            var coalescer = ChangeCoalescer()
            let start = ContinuousClock.now
            #expect(coalescer.take(at: start) == nil)
            #expect(coalescer.due == nil)

            coalescer.add(.changed)
            #expect(coalescer.take(at: start) == .changed)
            #expect(coalescer.take(at: start) == nil)
            #expect(coalescer.due == nil)

            for milliseconds in [1, 100, 249] {
                coalescer.add(.changed)
                #expect(coalescer.take(at: start + .milliseconds(milliseconds)) == nil)
                #expect(coalescer.due == start + .milliseconds(250))
            }
            #expect(coalescer.take(at: start + .milliseconds(260)) == .changed)
            #expect(coalescer.due == nil)

            // Counted from the delivery, not from when it was due.
            coalescer.add(.changed)
            #expect(coalescer.due == start + .milliseconds(510))
            #expect(coalescer.take(at: start + .milliseconds(509)) == nil)
            #expect(coalescer.take(at: start + .milliseconds(510)) == .changed)

            coalescer.add(.changed)
            #expect(coalescer.take(at: start + .seconds(10)) == .changed)
        }

        @Test func theStrongestPendingChangeIsKept() {
            var coalescer = ChangeCoalescer()
            let start = ContinuousClock.now
            coalescer.add(.changed)
            #expect(coalescer.take(at: start) == .changed)
            for change in [DirectoryChange.changed, .needsFullListing, .changed] {
                coalescer.add(change)
            }
            #expect(coalescer.take(at: start + .milliseconds(250)) == .needsFullListing)
            coalescer.add(.changed)
            #expect(coalescer.take(at: start + .milliseconds(500)) == .changed)
        }

        @Test func nothingFollowsRootChanged() {
            var coalescer = ChangeCoalescer()
            let start = ContinuousClock.now
            coalescer.add(.rootChanged)
            coalescer.add(.changed)
            #expect(coalescer.take(at: start) == .rootChanged)
            coalescer.add(.changed)
            #expect(coalescer.due == nil)
            #expect(coalescer.take(at: start + .seconds(1)) == nil)
        }

        @Test(arguments: [
            ([DirectoryChange.changed, .changed], DirectoryChange.changed),
            ([.changed, .needsFullListing], .needsFullListing),
            ([.needsFullListing, .changed, .changed], .needsFullListing),
            ([.needsFullListing, .rootChanged], .rootChanged),
        ])
        func aSlowConsumerGetsOnlyTheStrongestChange(_ changes: [DirectoryChange], _ expected: DirectoryChange) async {
            let (stream, continuation) = AsyncStream.makeStream(
                of: DirectoryChange.self, bufferingPolicy: .bufferingNewest(1))
            for change in changes {
                continuation.yieldKeepingStrongest(change)
            }
            continuation.finish()
            #expect(await stream.reduce(into: []) { $0.append($1) } == [expected])
        }
    }

    @Suite(.tags(.localDisk, .local), .serialized, DiskImageTrait([.apfs]))
    struct LocalDisk_Local_Events {
        private let disk = DiskFileSystem()

        @Test func creatingRenamingAndDeletingAreReported() async throws {
            let directory = try await makeDirectory("changes")
            let (first, second) = (try directory.appending("first"), try directory.appending("second"))
            try await settle(directory)
            try await observing(directory) { observer in
                let steps: [@Sendable () async throws -> Void] = [
                    { try await disk.writeFile(first, Data("x".utf8)) },
                    { try rename(first, to: second) },
                    { try await disk.remove(second) },
                ]
                for step in steps {
                    try await observer.waitUntilQuiet()
                    let before = observer.received.values.count
                    try await step()
                    try await waitUntil { observer.received.values.count > before }
                    try await expectFreshListing(of: directory)
                }
                #expect(observer.received.values.allSatisfy { $0.change == .changed })
            }
        }

        @Test func deeperChangesAreNotReported() async throws {
            let directory = try await makeDirectory("outer")
            let inner = try directory.appending("inner")
            let deepest = try inner.appending("deepest")
            try await disk.createDirectory(inner)
            try await disk.createDirectory(deepest)
            try await settle(directory)
            try await observing(directory) { outer in
                try await observing(inner) { control in
                    try await disk.writeFile(try deepest.appending("file"), Data())
                    try await disk.writeFile(try inner.appending("file"), Data())
                    try await waitUntil { !control.received.values.isEmpty }
                    try await Task.sleep(for: .seconds(1))
                    #expect(outer.delivered.values.isEmpty)
                }
            }
        }

        @Test func renamingTheDirectoryIsReportedAndEndsTheStream() async throws {
            let directory = try await makeDirectory("root")
            try await settle(directory)
            try await observing(directory) { observer in
                try rename(directory, to: try volume().appending("renamed"))
                try await waitUntil { !observer.ended.values.isEmpty }
                #expect(observer.received.values.last?.change == .rootChanged)
                #expect(observer.received.values.count { $0.change == .rootChanged } == 1)
            }
        }

        @Test func aBurstIsCoalesced() async throws {
            let directory = try await makeDirectory("burst")
            try await settle(directory)
            try await observing(directory) { observer in
                let start = ContinuousClock.now
                for number in 0..<500 {
                    let file = try directory.appending("file \(number)")
                    try await disk.writeFile(file, Data())
                    if number.isMultiple(of: 2) {
                        try await disk.remove(file)
                    } else {
                        try rename(file, to: try directory.appending("new \(number)"))
                    }
                }
                try await waitUntil { !observer.received.values.isEmpty }
                try await observer.waitUntilQuiet()
                for instants in [observer.received.values.map(\.instant), observer.delivered.values] {
                    // Ends at the last element: the quiet period would allow more of them.
                    let elapsed = try #require(instants.last) - start
                    #expect(instants.count <= Int(elapsed / .milliseconds(250)) + 1)
                }
                try await expectFreshListing(of: directory)
            }
        }

        @Test func aDroppedWatcherIsTornDown() async throws {
            let directory = try await makeDirectory("dropped")
            let teardowns = Recorder<Void>()
            _ = try await DirectoryWatcher(directory, pollingEvery: .seconds(60), onTeardown: { teardowns.append(()) })
            try await waitUntil { !teardowns.values.isEmpty }
            #expect(teardowns.values.count == 1)
        }

        @Test func aCancelledConsumerTearsDown() async throws {
            let directory = try await makeDirectory("cancelled")
            let teardowns = Recorder<Void>()
            let watcher = try await DirectoryWatcher(
                directory, pollingEvery: .milliseconds(50), onTeardown: { teardowns.append(()) })
            let received = Recorder<DirectoryChange>()
            let consumer = Task {
                for await change in watcher.changes { received.append(change) }
            }
            defer { consumer.cancel() }
            try await waitUntil { !received.values.isEmpty }
            #expect(teardowns.values.isEmpty)
            consumer.cancel()
            try await waitUntil { !teardowns.values.isEmpty }
            #expect(teardowns.values.count == 1)
            // Not torn down because the watcher was dropped.
            withExtendedLifetime(watcher) {}
        }

        @Test func aFinishedStreamIsTornDown() async throws {
            let directory = try await makeDirectory("finished")
            let teardowns = Recorder<Void>()
            let watcher = try await DirectoryWatcher(
                directory, pollingEvery: .seconds(60), onTeardown: { teardowns.append(()) })
            try rename(directory, to: try volume().appending("finished later"))
            try await waitUntil { !teardowns.values.isEmpty }
            #expect(teardowns.values.count == 1)
            // Nobody has read the stream yet, and the one change that waits is the strongest.
            #expect(await watcher.changes.reduce(into: []) { $0.append($1) } == [.rootChanged])
        }

        @Test func aDirectoryBehindASymlinkIsWatched() async throws {
            let directory = try await makeDirectory("target")
            let link = try volume().appending("link")
            try await disk.createSymlink(at: link, target: "target")
            try await settle(directory)
            try await observing(link) { observer in
                try await disk.writeFile(try directory.appending("file"), Data())
                try await waitUntil { !observer.received.values.isEmpty }
            }
        }

        /// APFS keeps the form in which a name was written, and FSEvents gets the path as a `CFString`.
        @Test(arguments: ["nfc-\u{e9}", "nfd-e\u{301}"])
        func aNameInEitherNormalisationIsWatched(_ name: String) async throws {
            let directory = try await makeDirectory(name)
            try await settle(directory)
            try await observing(directory) { observer in
                try await disk.writeFile(try directory.appending("file"), Data())
                try await waitUntil { !observer.received.values.isEmpty }
            }
        }

        @Test func pollingReportsAChangeWithoutAnEvent() async throws {
            let directory = try await makeDirectory("polled")
            try await settle(directory)
            try await observing(directory, pollingEvery: .milliseconds(100)) { observer in
                try await waitUntil { observer.received.values.count >= 2 }
                #expect(observer.received.values.allSatisfy { $0.change == .changed })
            }
        }

        @Test func aMissingDirectoryAndAFileAreRefused() async throws {
            let directory = try await makeDirectory("refused")
            let missing = try directory.appending("missing")
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data())
            await #expect(throws: VFSError.notFound(missing)) { try await DirectoryWatcher(missing) }
            await #expect(throws: VFSError.notADirectory(file)) { try await DirectoryWatcher(file) }
        }

        private func volume() throws -> VFSPath {
            try DiskFileSystem.path(try #require(DiskImages.current?.mountPoints[.apfs]))
        }

        private func makeDirectory(_ name: String) async throws -> VFSPath {
            let path = try volume().appending(name)
            try await disk.createDirectory(path)
            return path
        }

        /// Waits until the events of the changes that a test has made before it starts to watch have passed.
        private func settle(_ directory: VFSPath) async throws {
            try await observing(directory) { observer in
                let marker = try directory.appending("marker")
                try await disk.writeFile(marker, Data())
                try await disk.remove(marker)
                try await waitUntil { !observer.received.values.isEmpty }
                try await observer.waitUntilQuiet()
            }
        }

        private func expectFreshListing(of directory: VFSPath) async throws {
            let listed = try await LocalFS().entries(directory).map(\.name)
            let expected = try await disk.entries(directory).map(\.name)
            #expect(listed.count == expected.count)
            #expect(Set(listed) == Set(expected))
        }
    }

    /// What a watcher delivers at its source and what its consumer receives.
    private struct Observer: Sendable {
        let delivered = Recorder<ContinuousClock.Instant>()
        let received = Recorder<(change: DirectoryChange, instant: ContinuousClock.Instant)>()
        let ended = Recorder<Void>()

        /// Longer than the latency of FSEvents and the interval of the coalescer together.
        func waitUntilQuiet() async throws {
            try await withDeadline(.seconds(60)) {
                var count = -1
                while count != delivered.values.count {
                    count = delivered.values.count
                    try await Task.sleep(for: .milliseconds(800))
                }
            }
        }
    }

    private func rename(_ from: VFSPath, to: VFSPath) throws {
        try FileManager.default.moveItem(
            atPath: DiskFileSystem.filePath(from), toPath: DiskFileSystem.filePath(to))
    }

    /// Consumes the changes of a watcher as fast as they come while `body` runs.
    private func observing(
        _ directory: VFSPath, pollingEvery interval: Duration? = nil,
        _ body: @Sendable (Observer) async throws -> Void
    ) async throws {
        let observer = Observer()
        let watcher = try await DirectoryWatcher(
            directory, pollingEvery: interval, onDeliver: { _ in observer.delivered.append(.now) })
        let consumer = Task {
            for await change in watcher.changes { observer.received.append((change, .now)) }
            observer.ended.append(())
        }
        defer { consumer.cancel() }
        try await body(observer)
    }

    private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async throws {
        try await withDeadline(.seconds(30)) {
            while !condition() {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }
#endif
