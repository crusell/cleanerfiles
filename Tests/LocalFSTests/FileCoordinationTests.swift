#if canImport(Darwin)
    import Darwin
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// With a double, or with the real coordinator on plain files. No test touches a folder of a File Provider.
    @Suite(.tags(.localDisk, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
    struct LocalDisk_Local_Coordination {
        private let disk = DiskFileSystem()
        private static let queueLabel = "org.crusell.cleanerfiles.localfs"

        // MARK: - An access that somebody else holds for us

        @Test func whereTheAccessIsHeldNoneIsAskedFor() async throws {
            let directory = try await folder("folder", text: "original")
            let held = try directory.appending("held")
            let coordinator = CoordinatorDouble()
            let files = coordinator.fileSystem().withAccessHeld(at: held)
            try await files.rename(directory.appending("file"), to: held, overwrite: false)
            try await files.setAttributes(held, AttributeChanges(permissions: 0o600))
            try await files.remove(held)
            try await files.createDirectory(held)
            try await files.openWrite(held.appending("inside"), options: WriteOptions(mode: .truncate)).finish()
            try await files.rename(held.appending("inside"), to: held.appending("renamed"), overwrite: false)
            #expect(coordinator.events.values.isEmpty)
        }

        @Test func besideAHeldPlaceTheAccessIsAskedFor() async throws {
            let directory = try await folder("folder", text: "original")
            let (file, other) = (try directory.appending("file"), try directory.appending("held2"))
            let coordinator = CoordinatorDouble()
            let files = coordinator.fileSystem().withAccessHeld(at: try directory.appending("held"))
            try await files.rename(file, to: other, overwrite: false)
            await coordinator.waitForTheEnd()
            #expect(coordinator.events.values == [.granted(.move(file, to: other)), .ended(openDescriptors: 0)])
        }

        /// As when a file is promised to another app: that one holds the access until the file is there.
        @Test(.timeLimit(.minutes(1)))
        func aFileArrivesWhileItsReceiverHoldsTheAccess() async throws {
            let directory = try await folder("folder", text: "original")
            let held = try directory.appending("held")
            let (holding, isHeld) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                NSFileCoordinator().coordinate(
                    writingItemAt: URL(filePath: DiskFileSystem.filePath(held)), error: nil
                ) { _ in
                    isHeld.finish()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
            for await _ in holding {}
            let start = ContinuousClock.now
            try await system.withAccessHeld(at: held).rename(directory.appending("file"), to: held, overwrite: false)
            #expect(ContinuousClock.now - start < .seconds(4))
            release.signal()
            #expect(try contents(of: directory) == ["held": "original"])
        }

        // MARK: - One access per operation

        @Test(arguments: Operation.allCases)
        func aPlainPathIsNotCoordinated(_ operation: Operation) async throws {
            let directory = try await folder("folder", text: "original")
            let before = try contents(of: directory)
            let coordinator = CoordinatorDouble(isNeeded: false)
            try await operation.perform(in: directory, on: coordinator.fileSystem())
            #expect(coordinator.events.values.isEmpty)
            #expect(Set(coordinator.asked.values.map(\.path)) == Set(try operation.access(in: directory).paths))
            #expect(try contents(of: directory) == operation.applied(to: before))
        }

        /// The double grants the same names in another folder, as when an item was moved while the access was waited for.
        @Test(arguments: Operation.allCases)
        func anOperationMakesOneAccessAndUsesTheGrantedPaths(_ operation: Operation) async throws {
            let requested = try await folder("requested", text: "requested")
            let granted = try await folder("granted", text: "original")
            let before = (try contents(of: requested), try contents(of: granted))
            let access = try operation.access(in: requested)
            let coordinator = CoordinatorDouble(grants: try operation.access(in: granted))
            try await operation.perform(in: requested, on: coordinator.fileSystem())
            await coordinator.waitForTheEnd()
            #expect(coordinator.events.values == [.granted(access), .ended(openDescriptors: 0)])
            #expect(try contents(of: requested) == before.0)
            #expect(try contents(of: granted) == operation.applied(to: before.1))
        }

        @Test(arguments: Operation.allCases)
        func aRefusedAccessChangesNothing(_ operation: Operation) async throws {
            let directory = try await folder("folder", text: "original")
            let before = try contents(of: directory)
            let error = VFSError.other(domain: "test", code: 7, message: "refused")
            let coordinator = CoordinatorDouble(error: error)
            await #expect(throws: error) { try await operation.perform(in: directory, on: coordinator.fileSystem()) }
            #expect(coordinator.events.values.isEmpty)
            #expect(try contents(of: directory) == before)
        }

        /// The coordinator hands the error of the accessor back as it is.
        @Test(arguments: Operation.allCases)
        func anOperationThatFailsEndsItsAccess(_ operation: Operation) async throws {
            let missing = try #require(ScratchDirectory.current).path.appending("missing")
            let coordinator = CoordinatorDouble()
            let error = VFSError.notFound(operation.reads ? try missing.appending("file") : missing)
            await #expect(throws: error) { try await operation.perform(in: missing, on: coordinator.fileSystem()) }
            await coordinator.waitForTheEnd()
            #expect(
                coordinator.events.values
                    == [.granted(try operation.access(in: missing)), .ended(openDescriptors: 0)])
        }

        /// Either path of a rename can be the one that a provider manages.
        @Test(arguments: ["file", "new"])
        func aRenameAsksForBothPaths(_ managed: String) async throws {
            let directory = try await folder("folder", text: "original")
            let path = try directory.appending(managed)
            let coordinator = CoordinatorDouble(isNeededFor: { $0 == path })
            try await Operation.rename.perform(in: directory, on: coordinator.fileSystem())
            #expect(
                coordinator.events.values
                    == [.granted(try Operation.rename.access(in: directory)), .ended(openDescriptors: 0)])
        }

        // MARK: - The no-follow rule

        /// The folder is swapped while the access is waited for.
        @Test(arguments: Operation.allCases.filter { !$0.reads })
        func aSwapDuringTheWaitIsRefused(_ operation: Operation) async throws {
            let swap = try await DirectorySwap(in: try #require(ScratchDirectory.current).path)
            for (parent, text) in [(swap.place, "original"), (swap.victim, "victim")] {
                try await disk.writeFile(parent.appending("file"), Data(text.utf8))
            }
            let victim = try swap.victimContents()
            let original = try contents(of: swap.place)
            let hook = swap.hook(at: swap.place)
            let coordinator = CoordinatorDouble(beforeGrant: { hook(swap.place) })
            await #expect(throws: VFSError.notADirectory(swap.place)) {
                try await operation.perform(in: swap.place, on: coordinator.fileSystem())
            }
            #expect(swap.wasMade)
            #expect(try swap.victimContents() == victim)
            #expect(try swap.movedContents() == original)
        }

        // MARK: - Open files

        enum Ending: CaseIterable, Sendable {
            case closed, closedTwice, dropped
        }

        @Test(arguments: Ending.allCases)
        func theAccessOfASourceLastsUntilItIsClosed(_ ending: Ending) async throws {
            let file = try await folder("folder", text: "original").appending("file")
            let coordinator = CoordinatorDouble()
            var source: (any ByteSource)? = try await coordinator.fileSystem().openRead(file, offset: 0)
            #expect(try await source?.read(upTo: 4) == Data("orig".utf8))
            #expect(try await source?.read(upTo: 100) == Data("inal".utf8))
            #expect(try await source?.read(upTo: 100) == nil)
            try await coordinator.expectStillHeld(.read(file))
            switch ending {
            case .closed: await source?.close()
            case .closedTwice:
                await source?.close()
                await source?.close()
            case .dropped: source = nil
            }
            await coordinator.waitForTheEnd()
            #expect(coordinator.events.values == [.granted(.read(file)), .ended(openDescriptors: 0)])
        }

        enum SinkEnding: CaseIterable, Sendable {
            case finished, aborted, finishedAndAborted, dropped
        }

        @Test(arguments: SinkEnding.allCases)
        func theAccessOfASinkLastsUntilItHasEnded(_ ending: SinkEnding) async throws {
            let file = try await folder("folder", text: "original").appending("file")
            let coordinator = CoordinatorDouble()
            var sink: (any ByteSink)? = try await coordinator.fileSystem()
                .openWrite(file, options: WriteOptions(mode: .truncate))
            try await sink?.write(Data("da".utf8))
            try await sink?.write(Data("ta".utf8))
            try await coordinator.expectStillHeld(.write(file, replacing: true))
            switch ending {
            case .finished: try await sink?.finish()
            case .aborted: await sink?.abort()
            case .finishedAndAborted:
                try await sink?.finish()
                await sink?.abort()
            case .dropped: sink = nil
            }
            await coordinator.waitForTheEnd()
            #expect(
                coordinator.events.values == [.granted(.write(file, replacing: true)), .ended(openDescriptors: 0)])
            #expect(try contents(of: try #require(file.parent)) == ["file": "data"])
        }

        @Test func aFinishThatFailsEndsTheAccess() async throws {
            let file = try await folder("folder", text: "original").appending("file")
            let coordinator = CoordinatorDouble()
            let sink = try await coordinator.fileSystem()
                .openWrite(file, options: WriteOptions(mode: .truncate, permissions: 0o600))
            try #require(chflags(DiskFileSystem.filePath(file), UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(DiskFileSystem.filePath(file), 0) }
            await #expect(throws: VFSError.attributesNotSet) { try await sink.finish() }
            await coordinator.waitForTheEnd()
            #expect(
                coordinator.events.values == [.granted(.write(file, replacing: true)), .ended(openDescriptors: 0)])
        }

        /// After a failed write the file is still open, and `abort` ends it.
        @Test func aFailedWriteKeepsTheAccessUntilAbort() async throws {
            let file = try await folder("folder", text: "original").appending("file")
            let coordinator = CoordinatorDouble()
            let sink = try await coordinator.fileSystem()
                .openWrite(file, options: WriteOptions(mode: .resume(at: 8)))
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await sink.write(Data("data".utf8))
            }
            await #expect(throws: VFSError.cancelled) { try await task.value }
            await #expect(throws: VFSError.cancelled) { try await sink.finish() }
            try await coordinator.expectStillHeld(.write(file, replacing: false))
            await sink.abort()
            await coordinator.waitForTheEnd()
            #expect(
                coordinator.events.values
                    == [.granted(.write(file, replacing: false)), .ended(openDescriptors: 0)])
        }

        // MARK: - Threads

        @Test(arguments: Operation.allCases)
        func everyBlockingCallRunsOnTheQueue(_ operation: Operation) async throws {
            let directory = try await folder("folder", text: "original")
            let coordinator = CoordinatorDouble()
            let blocking = Recorder<String>()
            let fileSystem = coordinator.fileSystem(willBlock: { _ in blocking.append(currentQueueLabel()) })
            try await operation.perform(in: directory, on: fileSystem)
            await coordinator.waitForTheEnd()
            #expect(Set(coordinator.asked.values.map(\.queue)) == [Self.queueLabel])
            // A source reads once more to find the end.
            #expect(blocking.values.count >= (operation.reads ? 3 : 2))
            #expect(Set(blocking.values) == [Self.queueLabel])
            #expect(coordinator.queues.values.count == 1)
            #expect((coordinator.queues.values.first == Self.queueLabel) == !operation.opensAFile)
        }

        // MARK: - The coordinator of the system

        private var system: LocalFS {
            LocalFS(
                listing: .bulk,
                coordination: FileCoordination(
                    isNeeded: { _ in true }, coordinate: FileCoordination.system.coordinate))
        }

        @Test(.timeLimit(.minutes(5)), arguments: Operation.allCases)
        func theSystemCoordinates(_ operation: Operation) async throws {
            let directory = try await folder("folder", text: "original")
            let before = try contents(of: directory)
            try await operation.perform(in: directory, on: system)
            #expect(try contents(of: directory) == operation.applied(to: before))
        }

        @Test(.timeLimit(.minutes(5)))
        func theSystemKeepsTheErrorOfTheOperation() async throws {
            let directory = try await folder("folder", text: "original")
            let file = try directory.appending("file")
            let missing = try directory.appending("missing")
            await #expect(throws: VFSError.notFound(missing)) { try await system.openRead(missing, offset: 0) }
            await #expect(throws: VFSError.notFound(missing)) { try await system.remove(missing) }
            await #expect(throws: VFSError.alreadyExists(file)) { try await system.createDirectory(file) }
            await #expect(throws: VFSError.notFound(missing)) {
                try await system.rename(missing, to: file, overwrite: true)
            }
            #expect(try contents(of: directory) == ["file": "original"])
        }

        /// They have one purpose, so that `LocalFS` never waits for itself.
        @Test(.timeLimit(.minutes(5)))
        func aFileThatIsOpenForReadingCanBeWrittenAndReplaced() async throws {
            let directory = try await folder("folder", text: "original")
            let file = try directory.appending("file")
            let source = try await system.openRead(file, offset: 0)
            let sink = try await system.openWrite(file, options: WriteOptions(mode: .resume(at: 8)))
            try await sink.write(Data("data".utf8))
            #expect(try await source.read(upTo: 100) == Data("originaldata".utf8))
            try await system.setAttributes(file, AttributeChanges(permissions: 0o600))
            try await system.rename(file, to: directory.appending("FILE"), overwrite: false)
            try await sink.finish()
            try await system.remove(directory.appending("FILE"))
            await source.close()
            #expect(try contents(of: directory) == [:])
        }

        @Test(.timeLimit(.minutes(5)))
        func aSymlinkIsReadAtItsTargetAndRemovedItself() async throws {
            let directory = try await folder("folder", text: "original")
            let link = try directory.appending("link")
            try await disk.createSymlink(at: link, target: "file")
            #expect(try await system.readAll(link) == Data("original".utf8))
            try await system.remove(link)
            #expect(try contents(of: directory) == ["file": "original"])
        }

        /// Also when it was opened through a symlink: the content of the target is read, so the access is for that.
        @Test(.timeLimit(.minutes(5)), arguments: ["file", "link"])
        func anotherProgramWaitsForAnOpenFile(_ name: String) async throws {
            let directory = try await folder("folder", text: "original")
            let file = try directory.appending("file")
            try await disk.createSymlink(at: directory.appending("link"), target: "file")
            let source = try await system.openRead(directory.appending(name), offset: 0)
            let (ended, continuation) = AsyncStream<Void>.makeStream()
            let grants = Recorder<Date>()
            Thread.detachNewThread {
                NSFileCoordinator().coordinate(
                    writingItemAt: URL(filePath: DiskFileSystem.filePath(file)), error: nil
                ) { _ in grants.append(Date.now) }
                continuation.finish()
            }
            try await Task.sleep(for: .milliseconds(300))
            #expect(grants.values.isEmpty)
            await source.close()
            for await _ in ended {}
            #expect(grants.values.count == 1)
        }

        /// Before the system grants an access, it asks a program that shows the file to let go. This one moves it then.
        @Test(.timeLimit(.minutes(5)))
        func aFileThatWasMovedDuringTheWaitIsFound() async throws {
            let directory = try await folder("folder", text: "original")
            let file = URL(filePath: DiskFileSystem.filePath(try directory.appending("file")))
            let moved = URL(filePath: DiskFileSystem.filePath(try directory.appending("moved")))
            let presenter = Presenter(of: file) { presenter in
                let coordinator = NSFileCoordinator(filePresenter: presenter)
                coordinator.coordinate(
                    writingItemAt: file, options: .forMoving, writingItemAt: moved, options: .forReplacing, error: nil
                ) { from, to in
                    guard rename(from.path, to.path) == 0 else { return }
                    coordinator.item(at: from, didMoveTo: to)
                }
            }
            NSFileCoordinator.addFilePresenter(presenter)
            defer { NSFileCoordinator.removeFilePresenter(presenter) }
            #expect(try await system.readAll(directory.appending("file")) == Data("original".utf8))
            #expect(try contents(of: directory) == ["moved": "original"])
        }

        @Test(.timeLimit(.minutes(5)))
        func aRenameTellsWhoShowsTheFile() async throws {
            let directory = try await folder("folder", text: "original")
            let file = try directory.appending("file")
            let presenter = Presenter(of: URL(filePath: DiskFileSystem.filePath(file)))
            NSFileCoordinator.addFilePresenter(presenter)
            defer { NSFileCoordinator.removeFilePresenter(presenter) }
            try await system.rename(file, to: directory.appending("new"), overwrite: false)
            #expect(await presenter.moves.first { _ in true } == "new")
        }

        /// In a home folder of the test, with a link to the folder of a provider as many of them make.
        @Test func thePlacesOfFileProviders() async throws {
            let home = resolved(try await folder("home", text: "x"))
            var drive = home
            for name in ["Library", "CloudStorage", "Drive"] {
                drive = try drive.appending(name)
                try await disk.createDirectory(drive)
            }
            try await disk.writeFile(drive.appending("file"), Data("x".utf8))
            let link = try home.appending("Drive")
            try await disk.createSymlink(at: link, target: "Library/CloudStorage/Drive")
            try await disk.createSymlink(at: home.appending("link"), target: "Drive/file")
            for path in [
                drive, try drive.appending("file"), try drive.appending("missing"), link, try link.appending("file"),
                try link.appending("missing"), try home.appending("link"),
            ] {
                #expect(isManagedByFileProvider([path], home: home), "\(path)")
            }
            for path in [home, try home.appending("file"), try home.appending("missing"), .root] {
                #expect(!isManagedByFileProvider([path], home: home), "\(path)")
            }
        }

        /// The two share a folder, so what differs is the item itself: a folder of a provider, or a link into one.
        @Test(arguments: ["Library", "link"])
        func aPairInOneDirectoryIsManagedWhenEitherOneIs(_ kind: String) async throws {
            let home = resolved(try await folder("home", text: "x"))
            let library = try home.appending("Library")
            let cloud = try library.appending("CloudStorage")
            try await disk.createDirectory(library)
            try await disk.createDirectory(cloud)
            try await disk.writeFile(cloud.appending("file"), Data("x".utf8))
            try await disk.createSymlink(at: home.appending("link"), target: "Library/CloudStorage/file")
            let managed = kind == "link" ? try home.appending("link") : cloud
            let plain = try #require(managed.parent).appending("missing")
            let other = try #require(managed.parent).appending("other")
            #expect(isManagedByFileProvider([managed, plain], home: home))
            #expect(isManagedByFileProvider([plain, managed], home: home))
            #expect(!isManagedByFileProvider([plain, other], home: home))
        }

        @Test func aCopyThatMovedKeepsItsTarget() throws {
            let source = try DiskFileSystem.path("/source")
            let target = try DiskFileSystem.path("/target")
            let moved = try DiskFileSystem.path("/moved")
            let access = FileCoordination.Access.copy(source, to: target)
            #expect(access.paths == [source, target])
            #expect(access.moved(to: moved) == .copy(moved, to: target))
        }

        @Test func aTemporaryFileNeedsNoCoordination() async throws {
            let directory = try await folder("folder", text: "original")
            for path in [directory, try directory.appending("file"), try directory.appending("missing"), .root] {
                #expect(!FileCoordination.system.isNeeded([path]))
            }
        }

        @Test(arguments: [
            ("/Users/me/Library/CloudStorage/Drive/file", true), ("/Users/me/Library/CloudStorage", true),
            ("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a/b", true),
            ("/Users/me/Library/CloudStorage 2/file", false), ("/Users/me/Library/Caches/file", false),
            ("/Users/you/Library/CloudStorage/Drive/file", false), ("/Users/me", false), ("/", false),
        ])
        func theFoldersOfFileProviders(_ path: String, _ expected: Bool) throws {
            let home = try DiskFileSystem.path("/Users/me")
            #expect(isInCloudFolder(try DiskFileSystem.path(path), home: home) == expected)
        }

        // MARK: - Helpers

        /// A new directory with a file `file`.
        private func folder(_ name: String, text: String) async throws -> VFSPath {
            let path = try #require(ScratchDirectory.current).path.appending(name)
            try await disk.createDirectory(path)
            try await disk.writeFile(path.appending("file"), Data(text.utf8))
            return path
        }
    }

    extension LocalDisk_Local_Coordination {
        /// Each on a directory with a file `file` that holds "original".
        enum Operation: CaseIterable, Sendable {
            case read, checksum, create, truncate, resume, createDirectory, createSymlink, remove, rename, copy
            case setPermissions, setModified

            var reads: Bool { self == .read || self == .checksum }
            var opensAFile: Bool { reads || [.create, .truncate, .resume].contains(self) }

            func access(in directory: VFSPath) throws -> FileCoordination.Access {
                let file = try directory.appending("file")
                let new = try directory.appending("new")
                return switch self {
                case .read, .checksum: .read(file)
                case .create, .createDirectory, .createSymlink: .write(new, replacing: false)
                case .truncate: .write(file, replacing: true)
                // The date belongs to the content, and a provider may drop it from an access for metadata only.
                case .resume, .setModified: .write(file, replacing: false)
                case .setPermissions: .writeMetadata(file)
                case .remove: .delete(file)
                case .rename: .move(file, to: new)
                case .copy: .copy(file, to: new)
                }
            }

            func perform(in directory: VFSPath, on fileSystem: LocalFS) async throws {
                let file = try directory.appending("file")
                let new = try directory.appending("new")
                let data = Data("data".utf8)
                switch self {
                case .read: #expect(try await fileSystem.readAll(file) == Data("original".utf8))
                case .checksum:
                    #expect(
                        try await fileSystem.checksum(file, algorithm: .crc32)
                            == Digest.of(Data("original".utf8), .crc32))
                case .create: try await fileSystem.writeFile(new, data)
                case .truncate: try await fileSystem.writeFile(file, data, options: WriteOptions(mode: .truncate))
                case .resume: try await fileSystem.writeFile(file, data, options: WriteOptions(mode: .resume(at: 8)))
                case .createDirectory: try await fileSystem.createDirectory(new)
                case .createSymlink: try await fileSystem.createSymlink(at: new, target: "target")
                case .remove: try await fileSystem.remove(file)
                case .rename: try await fileSystem.rename(file, to: new, overwrite: false)
                case .copy: try await fileSystem.copyWithinFileSystem(file, to: new, progress: nil)
                case .setPermissions: try await fileSystem.setAttributes(file, AttributeChanges(permissions: 0o600))
                case .setModified:
                    let modified = Timestamp(
                        seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
                    try await fileSystem.setAttributes(file, AttributeChanges(modified: modified))
                }
            }

            func applied(to contents: [String: String]) -> [String: String] {
                var contents = contents
                switch self {
                case .read, .checksum, .setPermissions, .setModified: break
                case .create: contents["new"] = "data"
                case .truncate: contents["file"] = "data"
                case .resume: contents["file"] = "originaldata"
                case .createDirectory: contents["new"] = "directory"
                case .createSymlink: contents["new"] = "symlink to target"
                case .remove: contents["file"] = nil
                case .rename: contents["new"] = contents.removeValue(forKey: "file")
                case .copy: contents["new"] = contents["file"]
                }
                return contents
            }
        }
    }

    /// Grants every access at once and records what happens.
    private final class CoordinatorDouble: Sendable {
        enum Event: Equatable {
            case granted(FileCoordination.Access)  // the requested one
            /// How often the file was still open in this process.
            case ended(openDescriptors: Int)
        }

        let asked = Recorder<(path: VFSPath, queue: String)>()
        let events = Recorder<Event>()
        /// Where `coordinate` ran.
        let queues = Recorder<String>()
        private let isNeeded: @Sendable (VFSPath) -> Bool
        private let grants: FileCoordination.Access?
        private let error: VFSError?
        private let beforeGrant: @Sendable () -> Void

        init(
            isNeededFor: @escaping @Sendable (VFSPath) -> Bool = { _ in true },
            grants: FileCoordination.Access? = nil, error: VFSError? = nil,
            beforeGrant: @escaping @Sendable () -> Void = {}
        ) {
            isNeeded = isNeededFor
            self.grants = grants
            self.error = error
            self.beforeGrant = beforeGrant
        }

        convenience init(isNeeded: Bool) { self.init(isNeededFor: { _ in isNeeded }) }

        func fileSystem(willBlock: @escaping @Sendable (VFSPath) -> Void = { _ in }) -> LocalFS {
            let coordination = FileCoordination(
                isNeeded: { [self] paths in
                    for path in paths { asked.append((path, currentQueueLabel())) }
                    return paths.contains(where: isNeeded)
                },
                coordinate: { [self] access, accessor in
                    queues.append(currentQueueLabel())
                    if let error { throw error }
                    beforeGrant()
                    let granted = grants ?? access
                    let file = granted.paths.first.map(openFiles)
                    events.append(.granted(access))
                    defer { events.append(.ended(openDescriptors: file?() ?? 0)) }
                    try accessor(granted)
                })
            return LocalFS(listing: .bulk, coordination: coordination, willBlock: willBlock)
        }

        /// The access of an open file ends on a thread of its own, soon after the file was closed.
        func waitForTheEnd() async {
            let limit = ContinuousClock.now + .seconds(10)
            while events.values.count < 2, ContinuousClock.now < limit {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        /// Gives an access that ends too early the time to do so.
        func expectStillHeld(_ access: FileCoordination.Access) async throws {
            try await Task.sleep(for: .milliseconds(50))
            #expect(events.values == [.granted(access)])
        }
    }

    /// Another program that shows a file.
    private final class Presenter: NSObject, NSFilePresenter, Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        /// The names that the system said the file was given.
        let moves: AsyncStream<String>
        private let didMove: AsyncStream<String>.Continuation
        private let beforeReading: @Sendable (Presenter) -> Void

        init(of file: URL, beforeReading: @escaping @Sendable (Presenter) -> Void = { _ in }) {
            presentedItemURL = file
            (moves, didMove) = AsyncStream.makeStream()
            self.beforeReading = beforeReading
        }

        func relinquishPresentedItem(toReader reader: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
            beforeReading(self)
            reader(nil)
        }

        func presentedItemDidMove(to newURL: URL) { didMove.yield(newURL.lastPathComponent) }
    }

    /// Counts the descriptors of this process that refer to the file, also after it was renamed or removed.
    private func openFiles(_ path: VFSPath) -> @Sendable () -> Int {
        var file = stat()
        let exists = lstat(DiskFileSystem.filePath(path), &file) == 0
        let (device, inode) = (file.st_dev, file.st_ino)
        return {
            guard exists else { return 0 }
            return (0..<getdtablesize()).count { descriptor in
                var info = stat()
                return fstat(descriptor, &info) == 0 && info.st_dev == device && info.st_ino == inode
            }
        }
    }

    private func currentQueueLabel() -> String { String(cString: __dispatch_queue_get_label(nil)) }
#endif
