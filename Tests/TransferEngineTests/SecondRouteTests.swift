import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let file = TreeNode("file", .file(size: 1, seed: 1))

private func folder(_ name: String, _ children: TreeNode...) -> TreeNode { TreeNode(name, .directory(children)) }

private func date(
    _ seconds: Int64, _ precision: Timestamp.Precision = .nanosecond, nanoseconds: Int32 = 0, zoneKnown: Bool = true
) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: nanoseconds, precision: precision, zoneKnown: zoneKnown)
}

/// One tree, in which every folder has a date of its own. Only `lookalike` has a folder with the name of one in `top`.
private func server() async throws -> InMemoryFileSystem {
    let store = try await memory([
        folder(
            "srv",
            folder(
                "ftp", folder("top", folder("child", folder("grand", file)), file), folder("other", file),
                folder("lookalike", folder("child")), folder("in"), file))
    ])
    var folders = [VFSPath.root]
    var seconds: Int64 = 1_000_000
    while let next = folders.popLast() {
        try await store.setAttributes(next, AttributeChanges(modified: date(seconds)))
        seconds += 100_000
        for try await batch in store.list(next) {
            folders += try batch.filter { $0.kind == .directory }.map { try next.appending($0.name) }
        }
    }
    return store
}

private func isMarker(_ path: VFSPath?) -> Bool {
    path?.components.last?.display.hasSuffix(".cfmmark") == true
}

/// Where a marker is, anywhere in the store.
private func markers(in store: InMemoryFileSystem) async throws -> [VFSPath] {
    var folders = [VFSPath.root]
    var found: [VFSPath] = []
    while let next = folders.popLast() {
        for try await batch in store.list(next) {
            for entry in batch where entry.kind == .directory { folders.append(try next.appending(entry.name)) }
        }
        if isMarker(next) { found.append(next) }
    }
    return found
}

private func operation(move: Bool, _ sources: [Location], into directory: Location) -> JobSpec.Operation {
    // The root needs a new name.
    let sources = sources.map {
        SourceRef(location: $0, newName: $0.path.components.isEmpty ? FileName(raw: Data("new".utf8)) : nil)
    }
    return move
        ? .move(sources: sources, destinationDirectory: directory)
        : .copy(sources: sources, destinationDirectory: directory)
}

/// A folder and a destination that is this folder or lies in it, seen by two routes.
private struct Place: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// What the job sees: the file system of the sources, and that of the destination.
    let routes: @Sendable (InMemoryFileSystem) throws -> (source: AliasedFileSystem, destination: AliasedFileSystem)
    let source: String
    /// Beside the source, and never in it. Nil if nothing is.
    let other: String?
    let directory: String

    static let all: [Place] =
        twoConnections + lockedConnections + mountPoints + firmlink

    private static let twoConnections = ["srv/ftp/top", "srv/ftp/top/child"].map { directory in
        Place(
            testDescription: "two connections, into \(directory)",
            routes: { (.connection(to: $0), .connection(to: $0)) },
            source: "srv/ftp/top", other: "srv/ftp/other", directory: directory)
    }

    private static let lockedConnections =
        [
            ("srv/ftp/top", "srv/ftp/other", "top"), ("srv/ftp/top", "srv/ftp/other", "top/child"),
            // The root of the destination is the source.
            ("srv/ftp", nil, ""), ("srv/ftp", nil, "top/child"),
        ].map { source, other, directory in
            Place(
                testDescription: "\(source) into /\(directory) of a locked connection",
                routes: { (.connection(to: $0), .connection(to: $0, lockedInto: try path("srv/ftp"))) },
                source: source, other: other, directory: directory)
        }
        + [
            ("top", "other", "srv/ftp/top"), ("top", "other", "srv/ftp/top/child"),
            ("", nil, "srv/ftp"), ("", nil, "srv/ftp/top/child"),
        ].map { source, other, directory in
            Place(
                testDescription: "/\(source) of a locked connection into \(directory)",
                routes: { (.connection(to: $0, lockedInto: try path("srv/ftp")), .connection(to: $0)) },
                source: source, other: other, directory: directory)
        }

    private static let mountPoints = [
        ("Volumes/share/top", "Volumes/share/other", "Volumes/share-1/top"),
        ("Volumes/share/top", "Volumes/share/other", "Volumes/share-1/top/child"),
        // The mount points themselves.
        ("Volumes/share", nil, "Volumes/share-1"), ("Volumes/share", nil, "Volumes/share-1/top"),
        ("Volumes/share-1", nil, "Volumes/share"),
    ].map { source, other, directory in
        Place(
            testDescription: "\(source) into \(directory)",
            routes: {
                let mounts = AliasedFileSystem.mounts(
                    of: try path("srv/ftp"), in: $0, at: try path("Volumes/share"), try path("Volumes/share-1"))
                return (mounts, mounts)
            },
            source: source, other: other, directory: directory)
    }

    private static let firmlink = [
        ("srv/ftp/top", "srv/ftp/other", "System/Volumes/Data/srv/ftp/top"),
        ("srv/ftp/top", "srv/ftp/other", "System/Volumes/Data/srv/ftp/top/child"),
        ("System/Volumes/Data/srv/ftp/top", "srv/ftp/other", "srv/ftp/top"),
        ("System/Volumes/Data/srv/ftp/top", "srv/ftp/other", "srv/ftp/top/child"),
    ].map { source, other, directory in
        Place(
            testDescription: "\(source) into \(directory)",
            routes: {
                let both = AliasedFileSystem.firmlink(at: try path("System/Volumes/Data"), in: $0)
                return (both, both)
            },
            source: source, other: other, directory: directory)
    }
}

/// The server through two connections, with a consumer whose job copies `sources` of the first into a folder of the
/// second.
private struct TwoConnections {
    let store: InMemoryFileSystem
    var near: AliasedFileSystem
    var far: AliasedFileSystem
    let log = Recorder<Log.Line>()

    init(farRoot: String = "") async throws {
        store = try await server()
        near = .connection(to: store)
        far = .connection(to: store, lockedInto: try path(farRoot))
    }

    func job(move: Bool = false, _ sources: [String], into directory: String) throws -> TransferJob {
        newJob(
            operation(
                move: move, try sources.map { try .at($0, on: near.id) }, into: try .at(directory, on: far.id)))
    }

    /// `far` is recorded, so that the calls for the marker can be counted.
    func withConsumer(
        _ job: TransferJob, _ body: (ExpansionConsumer, RecordingFileSystem) async throws -> Void
    ) async throws {
        let recorded = RecordingFileSystem(far)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job, log: Log(.transferEngine, sink: { [log] in log.append($0) }),
                fileSystem: provider(near, recorded))
            try await body(consumer, recorded)
        }
    }
}

extension RecordingFileSystem {
    /// How often a folder was made and something removed. The lister does both for markers only.
    fileprivate var markerCalls: [Int] { [calls(.createDirectory).count, calls(.remove).count] }
}

extension ExpansionConsumer {
    /// The error of each source, in their order.
    fileprivate var sourceErrors: [VFSError?] { all.filter { $0.parentItemID == nil }.map(\.item.lastError) }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsSecondRoute {
    // MARK: Every route

    @Test(arguments: Place.all, [false, true])
    fileprivate func aFolderIsNotPutIntoItself(place: Place, move: Bool) async throws {
        let store = try await server()
        let listed = Recorder<VFSPath>()
        var (near, far) = try place.routes(store)
        near.before = { if $0.operation == .list { listed.append($0.paths[0]) } }
        far.before = near.before
        let made = Recorder<VFSPath>()
        far.after = { if $0.operation == .createDirectory { made.append($0.paths[0]) } }
        let source = try Location.at(place.source, on: near.id)
        let other = try place.other.map { try Location.at($0, on: near.id) }
        // One file system if the ids are equal: then `far` is first.
        let fileSystems = provider(far, near)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory,
                job: newJob(
                    operation(
                        move: move, [source] + [other].compactMap(\.self), into: .at(place.directory, on: far.id))),
                fileSystem: fileSystems)
            try await consumer.run()

            let items = await consumer.all
            #expect(items.first?.item.state == .failed)
            #expect(items.first?.item.lastError == .nameInvalid(source.path.components.last?.display ?? ""))
            #expect(!listed.values.contains { $0.components.starts(with: source.path.components) })
            #expect(!made.values.isEmpty)
            #expect(try await markers(in: store).isEmpty)
            // The other source goes on.
            if let other {
                let isRenamed = move && near.id == far.id
                let expected = isRenamed ? [other.path] : [other.path, try other.path.appending("file")]
                #expect(items.dropFirst().map(\.item.source?.path) == expected)
                #expect(items.dropFirst().allSatisfy { $0.item.state == .pending })
            }
            try await consumer.checkComplete()
        }
    }

    // MARK: One marker per batch

    /// The first source is a batch of its own, so a file comes first.
    @Test(arguments: [false, true])
    func theSourcesOfABatchShareOneMarker(onTwoFileSystems: Bool) async throws {
        var test = try await TwoConnections()
        let lookalike = try path("srv/ftp/lookalike")
        let hasEnded = Watched(false)
        let before: @Sendable (AliasedFileSystem.Call) async throws -> Void = { call in
            guard call.operation == .stat, isMarker(call.paths[0]),
                call.paths[0].components.starts(with: try path("srv/ftp/top/child").components)
            else { return }
            await hasEnded.wait { $0 }
        }
        let after: @Sendable (AliasedFileSystem.Call) async -> Void = { call in
            if call.operation == .stat, isMarker(call.paths[0]),
                call.paths[0].components.starts(with: lookalike.components)
            {
                hasEnded.update { $0 = true }
            }
        }
        test.near.before = before
        test.near.after = after
        var third = AliasedFileSystem.connection(to: test.store)
        third.after = after
        let far = RecordingFileSystem(test.far)
        let sources = [
            try Location.at("srv/ftp/file", on: test.near.id), try .at("srv/ftp/top", on: test.near.id),
            Location(fileSystem: onTwoFileSystems ? third.id : test.near.id, path: lookalike),
        ]
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory,
                job: newJob(operation(move: false, sources, into: .at("srv/ftp/top/child", on: far.id))),
                fileSystem: provider(test.near, third, far))
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil, .nameInvalid("top"), nil])
            #expect(far.markerCalls == [1, 1])
            #expect(try await markers(in: test.store).isEmpty)
            try await consumer.checkComplete()
        }
    }

    // MARK: The name

    @Test func theNamesAreTheSameInEveryProcess() throws {
        let job = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        #expect(FolderMarker.name(for: job).display == ".cfm-52a39b8a741b3ef4.cfmmark")
        #expect(FolderMarker.name(for: job, item: 7).display == ".cfm-05002aeb3070e3b1.cfmmark")
        #expect(FolderMarker.name(for: job, item: -1).display == ".cfm-b13027f76e22be0d.cfmmark")
    }

    /// The last digit of the lister's is even, and that of every item's is odd.
    @Test func theListerNeverUsesTheNameOfAnItem() throws {
        for _ in 0..<100 {
            let job = JobID()
            let isEven = { (name: FileName) in
                try #require(name.display.dropLast(".cfmmark".count).last?.hexDigitValue).isMultiple(of: 2)
            }
            #expect(try isEven(FolderMarker.name(for: job)))
            for item in [0, 1, .max, .random(in: 2...1_000_000)] as [JobItemID] {
                #expect(try !isEven(FolderMarker.name(for: job, item: item)))
            }
        }
    }

    // MARK: Every way out

    /// `lookalike` also has a folder `child`.
    @Test func aDestinationThatOnlyLooksSimilarIsAccepted() async throws {
        let test = try await TwoConnections()
        try await test.withConsumer(test.job(["srv/ftp/lookalike"], into: "srv/ftp/top/child")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(await consumer.all.count == 2)
            #expect(far.markerCalls == [1, 1])
            #expect(try await markers(in: test.store).isEmpty)
            try await consumer.checkComplete()
        }
    }

    /// The lister does not follow the link, so it never sees its copies.
    @Test func aLinkBelowTheSourceDoesNotCount() async throws {
        let test = try await TwoConnections()
        try await test.store.createSymlink(at: path("srv/ftp/other/top"), target: "/srv/ftp/top")
        try await test.withConsumer(test.job(["srv/ftp/other"], into: "srv/ftp/top/child")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(far.markerCalls == [1, 1])
            try await consumer.checkComplete()
        }
    }

    @Test func aLookUpThatIsRefusedMeansNotThere() async throws {
        var test = try await TwoConnections()
        test.near.before = { if isMarker($0.paths.first) { throw VFSError.permissionDenied($0.paths[0]) } }
        try await test.withConsumer(test.job(["srv/ftp/lookalike"], into: "srv/ftp/top/child")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(far.markerCalls == [1, 1])
            #expect(try await markers(in: test.store).isEmpty)
        }
    }

    /// The marker is there when the job is cancelled, and a call of a cancelled task fails.
    @Test func aCancelRemovesTheMarker() async throws {
        var test = try await TwoConnections()
        let isAsked = Watched(false)
        test.near.before = { call in
            guard isMarker(call.paths.first) else { return }
            isAsked.update { $0 = true }
            // Ends when the task is cancelled.
            await Watched(false).wait { $0 }
            throw VFSError.cancelled
        }
        test.far.before = { if $0.operation == .remove, Task.isCancelled { throw VFSError.cancelled } }
        try await test.withConsumer(test.job(["srv/ftp/top"], into: "srv/ftp/top/child")) { consumer, far in
            let run = await consumer.start()
            await isAsked.wait { $0 }
            let made = try await markers(in: test.store)
            #expect(made.count == 1)
            await consumer.cancel()
            await #expect(throws: (any Error).self) { try await run.value }
            #expect(await consumer.items.isEmpty)
            #expect(far.markerCalls == [1, 1])
            #expect(try await markers(in: test.store).isEmpty)
        }
    }

    enum LostCall: CaseIterable {
        case create, createThatWorked, lookUp, remove
    }

    /// The connections are back for the second run.
    @Test(arguments: LostCall.allCases)
    func aLostConnectionLeavesNoMarkerOnceTheListerHasRunAgain(call lost: LostCall) async throws {
        var test = try await TwoConnections()
        let isLost = Watched(false)
        let isOver = Watched(false)
        let store = test.store
        test.near.before = { call in
            if lost == .lookUp, isMarker(call.paths.first), !isOver.value { throw VFSError.connectionLost }
        }
        test.far.before = { call in
            guard !isOver.value else { return }
            if isLost.value { throw VFSError.connectionLost }
            switch (call.operation, lost) {
            case (.createDirectory, .createThatWorked): try await store.createDirectory(call.paths[0])
            case (.createDirectory, .create), (.remove, .remove): break
            default: return
            }
            isLost.update { $0 = true }
            throw VFSError.connectionLost
        }
        try await test.withConsumer(test.job(["srv/ftp/top"], into: "srv/ftp/top/child")) { consumer, _ in
            await #expect(throws: VFSError.connectionLost) { try await consumer.run() }
            #expect(await consumer.items.isEmpty)
            let isLeft = lost == .createThatWorked || lost == .remove
            #expect(try await markers(in: store).count == (isLeft ? 1 : 0))

            isOver.update { $0 = true }
            try await consumer.run()
            #expect(await consumer.sourceErrors == [.nameInvalid("top")])
            #expect(try await markers(in: store).isEmpty)
            try await consumer.checkComplete()
        }
        #expect(test.log.values.isEmpty)
    }

    /// Making the marker gives the destination a new date. Then nothing speaks for a second route any more.
    @Test func aMarkerThatWasLeftIsRemovedAlsoWithoutACandidate() async throws {
        var test = try await TwoConnections()
        let store = test.store
        let source = try path("srv/ftp/other")
        let directory = try path("srv/ftp/in")
        try await store.setAttributes(source, AttributeChanges(modified: date(5)))
        try await store.setAttributes(directory, AttributeChanges(modified: date(5)))
        let isOver = Watched(false)
        test.far.before = { if $0.operation == .remove, !isOver.value { throw VFSError.connectionLost } }
        try await test.withConsumer(test.job(["srv/ftp/other"], into: "srv/ftp/in")) { consumer, far in
            await #expect(throws: VFSError.connectionLost) { try await consumer.run() }
            #expect(try await markers(in: store).count == 1)
            try await store.setAttributes(directory, AttributeChanges(modified: date(900)))
            isOver.update { $0 = true }
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(try await markers(in: store).isEmpty)
            #expect(far.markerCalls == [2, 2])
        }
    }

    /// The call can have made the marker although its answer makes no sense.
    @Test(arguments: [
        VFSError.protocolViolation(detail: "?"), .other(domain: "server", code: 1, message: "?"),
    ])
    func aMarkerWhoseMakingFailedIsRemoved(error: VFSError) async throws {
        var test = try await TwoConnections()
        let store = test.store
        test.far.before = { call in
            guard call.operation == .createDirectory else { return }
            try await store.createDirectory(call.paths[0])
            throw error
        }
        try await test.withConsumer(test.job(["srv/ftp/lookalike"], into: "srv/ftp/top/child")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(far.markerCalls == [1, 1])
            #expect(try await markers(in: store).isEmpty)
        }
    }

    // MARK: A marker that stays

    /// Each source is a batch of its own, so the marker is made and found again.
    @Test func aRemovalThatIsRefusedIsLoggedOnceAndEndsNothing() async throws {
        var test = try await TwoConnections()
        test.far.before = { if $0.operation == .remove { throw VFSError.permissionDenied($0.paths[0]) } }
        let job = try test.job(["srv/ftp/top", "srv/ftp/lookalike"], into: "srv/ftp/top/child")
        try await test.withConsumer(job) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [.nameInvalid("top"), nil])
            #expect(far.markerCalls == [2, 2])
            #expect(
                try await markers(in: test.store)
                    == [path("srv/ftp/top/child").appending(FolderMarker.name(for: job.job.id))])
            try await consumer.checkComplete()
        }
        let line = try #require(test.log.values.first)
        #expect(test.log.values.count == 1)
        #expect(line.level == .warning)
        #expect(!line.standardErrorText.contains("srv"))
        #expect(!line.standardErrorText.contains("cfmmark"))
        #expect(line.standardErrorText.hasSuffix(": permissionDenied"))
    }

    /// What `M2-T18` has to look for: the name follows from the job, and the folder is in its spec.
    @Test func aLostConnectionAndACancelLeaveTheMarkerWhereTheSweepLooks() async throws {
        var test = try await TwoConnections()
        let isLost = Watched(false)
        let farID = test.far.id
        let sessions = Watched<FakeSessions?>(nil)
        test.far.before = { call in
            guard call.operation == .remove || isLost.value else { return }
            sessions.value?.setStatus(of: farID, isConnected: false)
            isLost.update { $0 = true }
            throw VFSError.connectionLost
        }
        let fake = FakeSessions([test.near, test.far])
        sessions.update { $0 = fake }
        try await withQueue(sessions: fake) { queue in
            let job = try await queue.queue.submit(
                test.job(["srv/ftp/top"], into: "srv/ftp/top/child").job.spec)
            await isLost.wait { $0 }
            try await queue.queue.cancel(job)
            #expect(try await queue.end(of: job).state == .cancelled)
            #expect(await queue.queue.wait { $0.isEmpty })
            #expect(
                try await markers(in: test.store)
                    == [path("srv/ftp/top/child").appending(FolderMarker.name(for: job))])
        }
    }

    // MARK: Without a marker

    @Test func withoutACandidateNoMarkerIsMade() async throws {
        let test = try await TwoConnections()
        let sources = ["srv/ftp/file", "srv/ftp/top", "srv/ftp/other", "srv/ftp/lookalike"]
        try await test.withConsumer(test.job(sources, into: "srv/ftp/in")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil, nil, nil, nil])
            #expect(far.markerCalls == [0, 0])
            // `srv`, `srv/ftp` and `srv/ftp/in` to resolve it, and its date twice for the one batch with folders.
            #expect(far.calls(.stat).count == 5)
        }
    }

    @Test(arguments: [
        VFSError.readOnly, .permissionDenied(.root), .unsupported(operation: "createDirectory"), .notFound(.root),
        .insufficientSpace,
    ])
    func aDestinationThatRefusesTheMarkerIsNotAskedFurther(error: VFSError) async throws {
        var test = try await TwoConnections()
        test.far.before = { if $0.operation == .createDirectory { throw error } }
        try await test.withConsumer(test.job(["srv/ftp/lookalike"], into: "srv/ftp/top/child")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(await consumer.all.count == 2)
            #expect(far.markerCalls == [1, 0])
            try await consumer.checkComplete()
        }
        #expect(test.log.values.isEmpty)
    }

    /// Nothing in the path of the destination says where in the source its root is. Only the file id of the folder
    /// would. The test ends here, because the lister alone copies nothing.
    @Test func aRootThatLiesDeeperInTheSourceIsNotFound() async throws {
        let test = try await TwoConnections(farRoot: "srv/ftp")
        try await test.withConsumer(test.job(["srv"], into: "")) { consumer, far in
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(far.markerCalls == [0, 0])
        }
    }

    // MARK: Dates

    fileprivate struct Dates: Sendable {
        var source: Timestamp?
        var root: Timestamp?
        var isPossible: Bool

        static let all: [Dates] = [
            Dates(source: date(5), root: date(5), isPossible: true),
            Dates(source: date(5), root: date(5, nanoseconds: 1), isPossible: false),
            Dates(source: date(5), root: nil, isPossible: true),
            Dates(source: nil, root: date(5), isPossible: true),
            Dates(source: date(5), root: date(500_000, zoneKnown: false), isPossible: true),
            Dates(source: date(5, nanoseconds: 9), root: date(6, .second), isPossible: true),
            Dates(source: date(5), root: date(7, .second), isPossible: false),
            Dates(source: date(90, .second), root: date(60, .minute), isPossible: true),
            Dates(source: date(60, .minute), root: date(121, .second), isPossible: false),
            Dates(source: date(0, .day), root: date(86_400, .second), isPossible: true),
            Dates(source: date(0, .day), root: date(86_401), isPossible: false),
            Dates(source: date(.max), root: date(.min, .second), isPossible: false),
        ]
    }

    /// The root of the destination has no name to compare. It is not the source here.
    @Test(arguments: Dates.all)
    fileprivate func datesThatCanBeThoseOfOneFolderAreCheckedWithAMarker(dates: Dates) async throws {
        let test = try await TwoConnections(farRoot: "srv/ftp/in")
        var near = RecordingFileSystem(test.near)
        var far = RecordingFileSystem(test.far)
        near.stated = { $0.components.count == 3 ? $1.dated(dates.source) : $1 }
        far.stated = { $0.components.isEmpty ? $1.dated(dates.root) : $1 }
        let fileSystems = provider(near, far)
        let job = try test.job(["srv/ftp/other"], into: "")
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: fileSystems)
            try await consumer.run()
            #expect(await consumer.sourceErrors == [nil])
            #expect(far.markerCalls == (dates.isPossible ? [1, 1] : [0, 0]))
            #expect(try await markers(in: test.store).isEmpty)
        }
    }

    /// As if an earlier source were written into the destination between the two looks at one folder.
    @Test func aDateThatChangesMeanwhileSaysNothing() async throws {
        var test = try await TwoConnections(farRoot: "srv/ftp")
        let store = test.store
        let looks = Watched(0)
        test.far.after = { call in
            guard call.operation == .stat, call.paths[0].components.isEmpty else { return }
            looks.update { $0 += 1 }
            guard looks.value == 1 else { return }
            await #expect(throws: Never.self) {
                try await store.setAttributes(path("srv/ftp"), AttributeChanges(modified: date(77)))
            }
        }
        try await test.withConsumer(test.job(["srv/ftp"], into: "")) { consumer, far in
            try await consumer.run()
            #expect(looks.value == 2)
            #expect(await consumer.sourceErrors == [.nameInvalid("ftp")])
            #expect(far.markerCalls == [1, 1])
        }
    }
}

extension Entry {
    fileprivate func dated(_ modified: Timestamp?) -> Entry {
        Entry(
            name: name, kind: kind, size: size, modified: modified, created: created, permissions: permissions,
            symlinkTarget: symlinkTarget, isHidden: isHidden, backendSpecific: backendSpecific)
    }
}

// MARK: - The file system of these tests

/// What the tests of conflicts rely on when they rename by a second route.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsAliasedFileSystem {
    private let top = "srv/ftp/top/file"

    @Test(arguments: [false, true])
    func nothingIsRenamedBetweenMountPoints(overwrite: Bool) async throws {
        let store = try await server()
        let mounts = AliasedFileSystem.mounts(
            of: try path("srv/ftp"), in: store, at: try path("Volumes/a"), try path("Volumes/b"))
        for to in ["Volumes/b/file", "Volumes/b/new", "outside"] {
            await #expect(throws: VFSError.unsupported(operation: "rename")) {
                try await mounts.rename(path("Volumes/a/file"), to: path(to), overwrite: overwrite)
            }
            await #expect(throws: VFSError.unsupported(operation: "copyWithinFileSystem")) {
                try await mounts.copyWithinFileSystem(path("Volumes/a/file"), to: path(to), progress: nil)
            }
        }
        try await mounts.rename(path("Volumes/a/file"), to: path("Volumes/a/new"), overwrite: overwrite)
        #expect(try await mounts.stat(path("Volumes/b/new"), followSymlinks: false).kind == .file)
        await #expect(throws: VFSError.notFound(try path("Volumes/b/file"))) {
            try await mounts.stat(path("Volumes/b/file"), followSymlinks: false)
        }
    }

    @Test func aFirmlinkIsOneVolumeWithTwoNamesForEachEntry() async throws {
        let store = try await server()
        let both = AliasedFileSystem.firmlink(at: try path("Data"), in: store)
        let other = try path("Data/\(top)")
        await #expect(throws: VFSError.alreadyExists(other)) {
            try await both.rename(path(top), to: other, overwrite: false)
        }
        try await both.rename(path(top), to: other, overwrite: true)
        #expect(try await store.stat(path(top), followSymlinks: false).kind == .file)
        await #expect(throws: VFSError.notFound(try path("none"))) {
            try await both.rename(path("none"), to: path("Data/none"), overwrite: true)
        }

        await #expect(throws: VFSError.alreadyExists(try path("Data/srv/ftp/file"))) {
            try await both.rename(path(top), to: path("Data/srv/ftp/file"), overwrite: false)
        }
        try await both.rename(path(top), to: path("Data/srv/ftp/new"), overwrite: false)
        #expect(try await store.stat(path("srv/ftp/new"), followSymlinks: false).kind == .file)
    }

    @Test(arguments: [false, true])
    func hardLinksAreNeverRenamedOntoEachOther(overwrite: Bool) async throws {
        let store = try await server()
        let link = "srv/ftp/file"
        var routes = [
            AliasedFileSystem.connection(to: store), .firmlink(at: try path("Data"), in: store),
            .mounts(of: .root, in: store, at: try path("Data")),
        ]
        for index in routes.indices { routes[index].hardLinks = [[try path(top), try path(link)]] }
        for route in routes {
            await #expect(throws: VFSError.alreadyExists(try path(link))) {
                try await route.rename(path(top), to: path(link), overwrite: overwrite)
            }
        }
        await #expect(throws: VFSError.alreadyExists(try path("Data/\(link)"))) {
            try await routes[1].rename(path(top), to: path("Data/\(link)"), overwrite: overwrite)
        }
    }

    @Test func twoConnectionsShowOneTreeUnderTwoIDs() async throws {
        let store = try await server()
        let whole = AliasedFileSystem.connection(to: store)
        let locked = AliasedFileSystem.connection(to: store, lockedInto: try path("srv/ftp"))
        #expect(whole.id != locked.id)
        try await locked.rename(path("top/file"), to: path("top/new"), overwrite: false)
        #expect(try await whole.stat(path("srv/ftp/top/new"), followSymlinks: false).kind == .file)
        try await locked.createDirectory(path("made"))
        try await whole.remove(path("srv/ftp/made"))
        await #expect(throws: VFSError.notFound(try path("made"))) { try await locked.remove(path("made")) }
        var names: [String] = []
        for try await batch in locked.list(.root) { names += batch.map(\.name.display) }
        #expect(names == ["file", "in", "lookalike", "other", "top"])
    }

    @Test func theHooksSeeEveryCallAsItWasMade() async throws {
        let calls = Recorder<String>()
        var locked = AliasedFileSystem.connection(to: try await server(), lockedInto: try path("srv/ftp"))
        locked.before = { calls.append("before \($0.operation) \($0.paths.map(\.components.count))") }
        locked.after = { calls.append("after \($0.operation)") }
        try await locked.rename(path("file"), to: path("top/new"), overwrite: false)
        await #expect(throws: VFSError.self) { try await locked.remove(path("top")) }
        #expect(calls.values == ["before rename [1, 2]", "after rename", "before remove [1]", "after remove"])
    }
}
