import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import SyncEngine

/// What the comparison asks a connection for. The index of a batch counts from 0.
private enum Call: Hashable, Sendable {
    case list(VFSPath, batch: Int)
    case stat(VFSPath)
    case checksum(VFSPath)
    case capabilities(VFSPath)
}

/// One connection to the tree of a `Side`. Nothing works on it any more once a call has lost it.
private struct Session: FileSystem {
    let side: Side
    /// Before the call is answered.
    let answer: @Sendable (Call) async throws -> Void
    let losses = Recorder<Call>()

    var id: FileSystemID { side.id }

    private func ask(_ call: Call) async throws {
        do {
            guard losses.values.isEmpty else { throw VFSError.connectionLost }
            try await answer(call)
        } catch let error as VFSError where error == .connectionLost || error.concernsConnection {
            losses.append(call)
            throw error
        }
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await ask(.capabilities(path))
        return try await side.capabilities(at: path)
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        let batches = side.list(directory)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var index = 0
                    for try await batch in batches {
                        try await ask(.list(directory, batch: index))
                        continuation.yield(batch)
                        index += 1
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await ask(.stat(path))
        return try await side.stat(path, followSymlinks: followSymlinks)
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await ask(.checksum(path))
        return try await side.checksum(path, algorithm: algorithm)
    }

    // The comparison changes nothing and opens nothing.
    func makeName(_ display: String) async throws -> FileName { throw VFSError.readOnly }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource { throw VFSError.readOnly }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink { throw VFSError.readOnly }
    func createDirectory(_ path: VFSPath) async throws { throw VFSError.readOnly }
    func remove(_ path: VFSPath) async throws { throw VFSError.readOnly }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws { throw VFSError.readOnly }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws { throw VFSError.readOnly }
}

/// Throws the next of its errors at each call that is one of `calls`.
private final class Faults: Sendable {
    private let calls: Set<Call>?
    private let errors: Mutex<[VFSError]>

    /// Nil: at every call.
    init(at calls: Set<Call>?, _ errors: [VFSError]) {
        self.calls = calls
        self.errors = Mutex(errors)
    }

    var left: Int { errors.withLock { $0.count } }

    func answer(_ call: Call) throws {
        guard calls?.contains(call) ?? true else { return }
        if let error = errors.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw error }
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Sync_Reconnect {
    private static let leftID = FileSystemID.connection(UUID())
    private static let rightID = FileSystemID.connection(UUID())

    private static func spec(
        _ left: VFSPath = .root, _ right: VFSPath = .root, isOneConnection: Bool = false
    ) -> SyncSpec {
        SyncSpec(
            left: Location(fileSystem: leftID, path: left),
            right: Location(fileSystem: isOneConnection ? leftID : rightID, path: right), mode: .mirror,
            compareBy: .checksum, exclude: Exclusions.defaultPatterns)
    }

    /// Listed in two batches.
    private static let big = folder("big", (0..<700).map { file("\($0)") })

    /// The big folder, one that only the left side has, and a last level that reports all that came before.
    private static func sides() async throws -> (Side, Side) {
        func tree(_ seed: UInt64) -> [TreeNode] {
            [
                big,
                folder("sums", [file("a"), file("b", seed: seed), file("c")]),
                folder("links", [link("l", to: "x")]),
                folder("x", [folder("y", [folder("z", [folder("last")])])]),
            ]
        }
        let only = folder("only", [file("o", size: 4), folder("deep", [file(".DS_Store"), file("p", size: 5)])])
        var left = try await Side(tree(1) + [only])
        let right = try await Side(tree(2) + [folder("gone", [file(".DS_Store"), folder("in", [file("q")])])])
        // So that the target is asked for with `stat`.
        left.listed = { directory, entries in
            directory == path("links") ? entries.map { $0.with() } : entries
        }
        return (left, right)
    }

    private static func run(
        _ comparison: TreeComparison, progress: @escaping TreeComparison.Progress = { _, _ in }
    ) async throws -> TreeComparison.Result {
        try await comparison.run(id: UUID(), createdAt: Date(timeIntervalSince1970: 0), progress: progress)
    }

    private static func noWait(_ waits: Recorder<Duration>) -> @Sendable (Duration) async throws -> Void {
        { waits.append($0) }
    }

    // MARK: - Lost connections

    @Test(
        "A connection that drops in the middle costs the plan nothing",
        arguments: [
            Call.stat(.root), .capabilities(.root), .list(.root, batch: 0), .list(path("big"), batch: 1),
            .checksum(path("sums", "b")), .list(path("x", "y"), batch: 0),
        ], [VFSError.connectionLost, .connectionRefused])
    fileprivate func aDrop(at call: Call, error: VFSError) async throws {
        try await Self.expectSamePlan(at: call, error, dropsLeft: true)
        try await Self.expectSamePlan(at: call, error, dropsLeft: false)
    }

    @Test("Also where only one side is asked")
    func aDropOnOneSide() async throws {
        try await Self.expectSamePlan(at: .stat(path("links", "l")), .connectionLost, dropsLeft: true)
        try await Self.expectSamePlan(at: .list(path("only", "deep"), batch: 0), .connectionLost, dropsLeft: true)
        // Read again item by item, because Mirror keeps it.
        try await Self.expectSamePlan(at: .list(path("gone", "in"), batch: 0), .connectionLost, dropsLeft: false)
    }

    private static func expectSamePlan(at call: Call, _ error: VFSError, dropsLeft: Bool) async throws {
        let (left, right) = try await sides()
        // What the last report says has been counted.
        func counted(_ reports: Recorder<Int>) -> TreeComparison.Progress { { count, _ in reports.append(count) } }
        let usual = Recorder<Int>()
        let expected = try await run(
            TreeComparison(spec: spec(), left: left, right: right), progress: counted(usual))
        #expect(!expected.plan.reconnectedDuringCompare)

        let faults = Faults(at: [call], [error])
        let dropped = Session(side: dropsLeft ? left : right) { try faults.answer($0) }
        let other = Session(side: dropsLeft ? right : left) { _ in }
        let asked = Recorder<FileSystemID>()
        let reports = Recorder<Int>()
        let result = try await run(
            TreeComparison(
                spec: spec(), left: dropsLeft ? dropped : other, right: dropsLeft ? other : dropped,
                reconnect: { id in
                    asked.append(id)
                    return Session(side: dropsLeft ? left : right) { _ in }
                }, sleep: { _ in Issue.record("A lost connection is not waited for here") }),
            progress: counted(reports))
        #expect(faults.left == 0, "\(call) was not asked for")
        #expect(result.entries == expected.entries)
        #expect(result.plan.counts == expected.plan.counts)
        #expect(result.plan.reconnectedDuringCompare)
        #expect(asked.values == [dropsLeft ? leftID : rightID])
        #expect(reports.values.last == usual.values.last)
        #expect(reports.values.max() == usual.values.max())
    }

    @Test("Giving up ends the comparison with its error")
    func givingUp() async throws {
        let (left, right) = try await Self.sides()
        func lost() -> Session { Session(side: left) { if case .list = $0 { throw VFSError.connectionLost } } }
        let attempts = Recorder<FileSystemID>()
        await #expect(throws: VFSError.hostNotFound("gone")) {
            try await Self.run(
                TreeComparison(
                    spec: Self.spec(), left: lost(), right: right,
                    reconnect: {
                        attempts.append($0)
                        throw VFSError.hostNotFound("gone")
                    }))
        }
        #expect(attempts.values == [Self.leftID])
        await #expect(throws: VFSError.connectionLost) {
            try await Self.run(TreeComparison(spec: Self.spec(), left: lost(), right: right))
        }
    }

    @Test("An error of the item that the reconnection gives ends the comparison too")
    func givingUpWithAnotherError() async throws {
        let (left, right) = try await Self.sides()
        let lost = Session(side: left) { if $0 == .list(path("big"), batch: 1) { throw VFSError.connectionLost } }
        await #expect(throws: VFSError.notFound(.root)) {
            try await Self.run(
                TreeComparison(
                    spec: Self.spec(), left: lost, right: right, reconnect: { _ in throw VFSError.notFound(.root) }))
        }
    }

    @Test("A login that the user stopped is not asked for again")
    func stoppedLogin() async throws {
        let (left, right) = try await Self.sides()
        let stopped = Session(side: left) { if case .list = $0 { throw VFSError.cancelled } }
        await #expect(throws: VFSError.cancelled) {
            try await Self.run(
                TreeComparison(
                    spec: Self.spec(), left: stopped, right: right,
                    reconnect: { _ in
                        Issue.record("connected again")
                        return left
                    }))
        }
    }

    @Test("A folder that loses every connection ends the comparison")
    func lostEveryTime() async throws {
        // Alone, because another folder would ask for a connection of its own accord.
        let (left, right) = (try await Side([Self.big]), try await Side([Self.big]))
        @Sendable func session() -> Session {
            Session(side: left) { if $0 == .list(path("big"), batch: 1) { throw VFSError.connectionLost } }
        }
        let attempts = Recorder<FileSystemID>()
        await #expect(throws: VFSError.connectionLost) {
            try await Self.run(
                TreeComparison(
                    spec: Self.spec(), left: session(), right: right,
                    reconnect: {
                        attempts.append($0)
                        return session()
                    }))
        }
        #expect(attempts.values.count == RetryPolicy.maxAttempts - 1)
    }

    /// Waits until as many calls are running as there are to be.
    private static func meeting(of count: Int) -> @Sendable () async throws -> Void {
        let arrived = Mutex(0)
        return {
            arrived.withLock { $0 += 1 }
            while arrived.withLock({ $0 }) < count { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    @Test("Two folders that fail together connect once")
    func failingTogether() async throws {
        let tree = [folder("a", [file("x"), folder("b")]), folder("c", [file("y"), folder("d")])]
        let (left, right) = (try await Side(tree), try await Side(tree))
        let expected = try await Self.run(TreeComparison(spec: Self.spec(), left: left, right: right))
        let meet = Self.meeting(of: 2)
        let dropped = Session(side: left) { call in
            guard call == .list(path("a"), batch: 0) || call == .list(path("c"), batch: 0) else { return }
            try await meet()
            throw VFSError.connectionLost
        }
        let asked = Recorder<FileSystemID>()
        let result = try await Self.run(
            TreeComparison(
                spec: Self.spec(), left: dropped, right: right,
                reconnect: {
                    asked.append($0)
                    try await Task.sleep(for: .milliseconds(20))
                    return Session(side: left) { _ in }
                }))
        #expect(dropped.losses.values.count == 2)
        #expect(asked.values == [Self.leftID])
        #expect(result.entries == expected.entries)
        #expect(result.plan.reconnectedDuringCompare)
    }

    @Test("Both sides can drop, each with its own connection")
    func bothSidesDrop() async throws {
        let (left, right) = try await Self.sides()
        let expected = try await Self.run(TreeComparison(spec: Self.spec(), left: left, right: right))
        let meet = Self.meeting(of: 2)
        func dropped(_ side: Side) -> Session {
            Session(side: side) { call in
                guard call == .list(path("big"), batch: 1) else { return }
                try await meet()
                throw VFSError.connectionLost
            }
        }
        let asked = Recorder<FileSystemID>()
        let result = try await Self.run(
            TreeComparison(
                spec: Self.spec(), left: dropped(left), right: dropped(right),
                reconnect: {
                    asked.append($0)
                    return Session(side: $0 == Self.leftID ? left : right) { _ in }
                }))
        #expect(result.entries == expected.entries)
        #expect(Set(asked.values) == [Self.leftID, Self.rightID])
        #expect(asked.values.count == 2)
    }

    @Test("Two sides on one connection need one reconnection, and keep one limit", arguments: [1, 2])
    func oneConnection(limit: Int) async throws {
        let folders = (0..<4).map { folder("\($0)", [file("x"), file("y")]) }
        var side = try await Side([folder("left", folders + [folder("more")]), folder("right", folders)])
        side.capabilities.maxConcurrentOperations = limit
        let (shared, spec) = (side, Self.spec(path("left"), path("right"), isOneConnection: true))
        let expected = try await Self.run(TreeComparison(spec: spec, left: shared, right: shared))

        let running = Mutex((now: 0, most: 0))
        @Sendable func session(losing lost: VFSPath?) -> Session {
            Session(side: shared) { call in
                running.withLock {
                    $0.now += 1
                    $0.most = max($0.most, $0.now)
                }
                defer { running.withLock { $0.now -= 1 } }
                try await Task.sleep(for: .milliseconds(2))
                if let lost, call == .list(lost, batch: 0) { throw VFSError.connectionLost }
            }
        }
        for lost in [path("left", "1"), path("right", "1"), path("left"), path("right")] {
            running.withLock { $0 = (0, 0) }
            let asked = Recorder<FileSystemID>()
            let dropped = session(losing: lost)
            let result = try await Self.run(
                TreeComparison(
                    spec: spec, left: dropped, right: dropped,
                    reconnect: {
                        asked.append($0)
                        return session(losing: nil)
                    }))
            #expect(asked.values == [Self.leftID])
            #expect(result.entries == expected.entries)
            #expect(result.plan.reconnectedDuringCompare)
            #expect(running.withLock { $0.most } == limit)
        }
    }

    // MARK: - A server that is busy

    @Test(
        "A server that is busy or slow once is asked again after the wait of the queue",
        arguments: [
            Call.stat(.root), .capabilities(.root), .list(path("big"), batch: 1), .stat(path("links", "l")),
            .checksum(path("sums", "b")), .list(path("only", "deep"), batch: 0),
        ],
        [
            (VFSError.serverBusy(), Duration.seconds(1)), (.serverBusy(retryAfter: 3), .seconds(4)),
            (.timedOut, .seconds(1)),
        ])
    fileprivate func busyOnce(call: Call, answer: (error: VFSError, wait: Duration)) async throws {
        let (left, right) = try await Self.sides()
        let expected = try await Self.run(TreeComparison(spec: Self.spec(), left: left, right: right))
        let faults = Faults(at: [call], [answer.error])
        let waits = Recorder<Duration>()
        let result = try await Self.run(
            TreeComparison(
                spec: Self.spec(), left: Session(side: left) { try faults.answer($0) }, right: right,
                reconnect: { _ in
                    Issue.record("connected again")
                    return left
                }, retry: RetryPolicy(jitter: { 1 }), sleep: Self.noWait(waits)))
        #expect(faults.left == 0, "\(call) was not asked for")
        #expect(waits.values == [answer.wait])
        #expect(result.entries == expected.entries)
        #expect(result.plan.counts == expected.plan.counts)
        #expect(!result.plan.reconnectedDuringCompare)
    }

    @Test("A server that stays busy ends the comparison after the last attempt", arguments: [0, 1])
    func busyForEver(batch: Int) async throws {
        let (left, right) = try await Self.sides()
        let faults = Faults(
            at: [.list(path("big"), batch: batch)], Array(repeating: .serverBusy(), count: RetryPolicy.maxAttempts))
        let waits = Recorder<Duration>()
        await #expect(throws: VFSError.serverBusy()) {
            try await Self.run(
                TreeComparison(
                    spec: Self.spec(), left: Session(side: left) { try faults.answer($0) }, right: right,
                    retry: RetryPolicy(jitter: { 1 }), sleep: Self.noWait(waits)))
        }
        #expect(faults.left == 0)
        #expect(waits.values == [1, 2, 4, 8].map { .seconds($0) })
    }

    // MARK: - Cancelling

    /// The wait would be longer than the time limit of the suite.
    private static func expectEndsAtOnce(
        _ comparison: TreeComparison, whenWaiting started: Recorder<Bool>
    ) async throws {
        let task = Task { try await run(comparison) }
        while started.values.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test("Cancelling ends the wait for a busy server")
    func cancelWhileBusy() async throws {
        let (left, right) = try await Self.sides()
        let started = Recorder<Bool>()
        let busy = Session(side: left) { if case .list = $0 { throw VFSError.serverBusy() } }
        try await Self.expectEndsAtOnce(
            TreeComparison(
                spec: Self.spec(), left: busy, right: right,
                sleep: { _ in
                    started.append(true)
                    try await Task.sleep(for: .seconds(3_600))
                }), whenWaiting: started)
    }

    @Test("Cancelling ends the wait for a connection")
    func cancelWhileReconnecting() async throws {
        let (left, right) = try await Self.sides()
        let started = Recorder<Bool>()
        let lost = Session(side: left) { if case .list = $0 { throw VFSError.connectionLost } }
        try await Self.expectEndsAtOnce(
            TreeComparison(
                spec: Self.spec(), left: lost, right: right,
                reconnect: { _ in
                    started.append(true)
                    try await Task.sleep(for: .seconds(3_600))
                    return left
                }), whenWaiting: started)
    }
}
