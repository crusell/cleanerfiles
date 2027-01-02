import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SyncEngine
@testable import TransferEngine

/// What a job asks a side for. The paths are below the root of the side.
enum SideCall: Hashable, Sendable {
    case stat(String)
    case list(String)
    case openRead(String)
    case openWrite(String)
    case write(String)
    case rename(to: String)
    case createDirectory(String)
    case createSymlink(String)
    case remove(String)
    case removeMany
    case trash(String)
}

enum Moment: Sendable { case before, after }

/// What happens at a chosen call. Every call fails while the engine is lost.
final class SideHooks: Sendable {
    private struct Rule {
        let moment: Moment
        let call: SideCall
        var callsLeft: Int
        let action: @Sendable () async throws -> Void
    }

    private struct State {
        var rules: [Rule] = []
        var isLost = false
    }

    private let state = Mutex(State())
    let calls = Recorder<SideCall>()

    /// Runs `action` once, at the call with this number from now on. The caller sees its error.
    func on(
        _ moment: Moment, _ call: SideCall, number: Int = 1, _ action: @escaping @Sendable () async throws -> Void
    ) {
        state.withLock { $0.rules.append(Rule(moment: moment, call: call, callsLeft: number, action: action)) }
    }

    /// A test whose call never came has tested nothing.
    var hasUnusedRules: Bool { state.withLock { !$0.rules.isEmpty } }

    var isLost: Bool {
        get { state.withLock { $0.isLost } }
        set { state.withLock { $0.isLost = newValue } }
    }

    func reach(_ moment: Moment, _ call: SideCall) async throws {
        if moment == .before { calls.append(call) }
        let due = try state.withLock { state in
            if state.isLost { throw VFSError.connectionLost }
            for index in state.rules.indices
            where state.rules[index].moment == moment && state.rules[index].call == call {
                state.rules[index].callsLeft -= 1
            }
            let due = state.rules.filter { $0.callsLeft == 0 }
            state.rules.removeAll { $0.callsLeft == 0 }
            return due.map(\.action)
        }
        for action in due { try await action() }
    }
}

/// One side of a sync that is really carried out: a tree in memory, whose root is a folder in it, because its Trash is
/// beside that.
struct SyncedSide: FileSystem {
    static let root = path("root")

    /// Writable, whatever the capabilities say. What a test changes here passes the hooks by.
    let tree: InMemoryFileSystem
    private let view: InMemoryFileSystem
    let hooks = SideHooks()
    /// What the server makes of a listing.
    var listed: @Sendable ([Entry]) -> [Entry] = { $0 }
    /// A folder that is another disk, one without a Trash.
    var diskWithoutTrash: String?

    init(_ id: FileSystemID, _ nodes: [TreeNode], _ capabilities: Capabilities) async throws {
        tree = InMemoryFileSystem(id: id)
        view = tree.view(capabilities: capabilities)
        try await TreeBuilder.build([folder("root", nodes)], in: .root, on: tree)
    }

    var id: FileSystemID { tree.id }
    var location: Location { Location(fileSystem: id, path: Self.root) }

    private func calling<Value: Sendable>(
        _ call: SideCall, _ body: () async throws -> Value
    ) async throws -> Value {
        try await hooks.reach(.before, call)
        let value = try await body()
        try await hooks.reach(.after, call)
        return value
    }

    private func name(_ path: VFSPath) -> String {
        path.components.dropFirst(Self.root.components.count).map(\.display).joined(separator: "/")
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        var capabilities = try await view.capabilities(at: path)
        if let disk = diskWithoutTrash, name(path) == disk || name(path).hasPrefix(disk + "/") {
            capabilities.trash = false
        }
        return capabilities
    }
    func makeName(_ display: String) async throws -> FileName { try await view.makeName(display) }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        let (batches, call) = (view.list(directory), SideCall.list(name(directory)))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await hooks.reach(.before, call)
                    for try await batch in batches { continuation.yield(listed(batch)) }
                    try await hooks.reach(.after, call)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await calling(.stat(name(path))) { try await view.stat(path, followSymlinks: followSymlinks) }
    }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await calling(.openRead(name(path))) { try await view.openRead(path, offset: offset) }
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await calling(.openWrite(name(path))) {
            Sink(wrapped: try await view.openWrite(path, options: options), hooks: hooks, name: name(path))
        }
    }
    func createDirectory(_ path: VFSPath) async throws {
        try await calling(.createDirectory(name(path))) { try await view.createDirectory(path) }
    }
    func createSymlink(at path: VFSPath, target: String) async throws {
        try await calling(.createSymlink(name(path))) { try await view.createSymlink(at: path, target: target) }
    }
    func remove(_ path: VFSPath) async throws {
        try await calling(.remove(name(path))) { try await view.remove(path) }
    }
    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await calling(.remove(name(path))) { try await view.remove(path, isDirectory: isDirectory) }
    }
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await calling(.removeMany) { try await view.removeMany(paths) }
    }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await calling(.rename(to: name(to))) { try await view.rename(from, to: to, overwrite: overwrite) }
    }
    func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await calling(.trash(name(path))) { try await view.trash(path) }
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await view.setAttributes(path, changes)
    }
    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await view.resumableWriteOffset(path, uploadID: uploadID)
    }
    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await view.checksum(path, algorithm: algorithm)
    }
    func freeSpace(at path: VFSPath) async throws -> UInt64 { try await view.freeSpace(at: path) }

    private struct Sink: ByteSink {
        let wrapped: any ByteSink
        let hooks: SideHooks
        let name: String

        var uploadID: String? { get async { await wrapped.uploadID } }
        var leavesGap: Bool { get async { await wrapped.leavesGap } }
        func write(_ data: Data) async throws {
            try await hooks.reach(.before, .write(name))
            try await wrapped.write(data)
            try await hooks.reach(.after, .write(name))
        }
        func finish() async throws { try await wrapped.finish() }
        func abort() async { await wrapped.abort() }
    }

    // MARK: For the tests

    enum Held: Equatable {
        case folder
        case link(to: String)
        case file(Data)
    }

    private func at(_ name: String) throws -> VFSPath {
        try name.split(separator: "/").reduce(Self.root) { try $0.appending(FileName(raw: Data($1.utf8))) }
    }

    /// All that is below the root, by its path.
    func held() async throws -> [String: Held] { try await held(below: Self.root) }

    /// The names of what is in the Trash, at every depth.
    func trashed() async throws -> Set<String> {
        do { return Set(try await held(below: path(".Trash")).keys) } catch VFSError.notFound { return [] }
    }

    private func held(below root: VFSPath) async throws -> [String: Held] {
        var result: [String: Held] = [:]
        var waiting = [root]
        while let directory = waiting.popLast() {
            for entry in try await tree.entries(directory) {
                let path = try directory.appending(entry.name)
                let name = path.components.dropFirst(root.components.count).map(\.display).joined(separator: "/")
                switch entry.kind {
                case .directory:
                    waiting.append(path)
                    result[name] = .folder
                case .symlink: result[name] = .link(to: entry.symlinkTarget ?? "?")
                default: result[name] = .file(try await tree.readAll(path))
                }
            }
        }
        return result
    }

    func has(_ name: String) async throws -> Bool { try await held()[name] != nil }

    /// Puts `node` into `folder`, in the place of what has its name.
    func put(_ node: TreeNode, in folder: String = "") async throws {
        let directory = try at(folder)
        let path = try directory.appending(node.name)
        if try await tree.entryIfPresent(at: path) != nil { try await tree.removeTree(path) }
        try await TreeBuilder.build([node], in: directory, on: tree)
    }

    func delete(_ name: String) async throws { try await tree.removeTree(at(name)) }
}

private final class SyncSessions: SessionProvider {
    private let sides: [FileSystemID: SyncedSide]
    private let lost = Mutex<Set<FileSystemID>>([])

    init(_ sides: [SyncedSide]) { self.sides = Dictionary(uniqueKeysWithValues: sides.map { ($0.id, $0) }) }

    func setConnected(_ isConnected: Bool, _ id: FileSystemID) {
        lost.withLock { if isConnected { $0.remove(id) } else { $0.insert(id) } }
    }

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        SessionStatus(
            isConnected: !lost.withLock { $0.contains(fileSystem) }, transferSlots: fileSystem == .local ? nil : 4,
            canResumeRead: true, canResumeWrite: true, canRemoveMany: true)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        guard let side = sides[fileSystem] else { throw VFSError.connectionLost }
        return side
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        TransferSession(fileSystem: try await browseSession(fileSystem), close: {})
    }
}

/// How a job has ended.
struct SyncOutcome {
    var job: Job
    var items: [JobItem]

    /// By the path below the root of the side that the item comes from.
    func item(_ name: String) -> JobItem? { items.first { Self.name(of: $0) == name } }

    /// The warnings of the items that were skipped.
    var skipped: [String: [String]] {
        Dictionary(
            items.filter { $0.state == .skipped }.map { (Self.name(of: $0), $0.warnings) },
            uniquingKeysWith: { $0 + $1 })
    }

    /// The names of the items that have neither been carried out nor skipped.
    var undone: [String] { items.filter { $0.state != .done && $0.state != .skipped }.map(Self.name) }

    private static func name(of item: JobItem) -> String {
        (item.source?.path.components ?? []).dropFirst(SyncedSide.root.components.count).map(\.display)
            .joined(separator: "/")
    }
}

/// A local folder on the left and one on a server on the right, with what is made of them.
struct Synced: Sendable {
    var left: SyncedSide
    let right: SyncedSide
    var spec: SyncSpec

    /// The server has no Trash, as none has.
    static var server: Capabilities {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.trash = false
        return capabilities
    }

    init(
        _ left: [TreeNode], _ right: [TreeNode], _ mode: SyncSpec.Mode = .mirror,
        _ direction: SyncSpec.Direction = .leftToRight, compareBy: SyncSpec.Comparison = .sizeAndModified,
        exclude: [String] = [], trashes: Bool = true, leftCapabilities: Capabilities = .inMemoryDefault,
        rightCapabilities: Capabilities = server
    ) async throws {
        self.left = try await SyncedSide(.local, left, leftCapabilities)
        self.right = try await SyncedSide(.connection(UUID()), right, rightCapabilities)
        spec = SyncSpec(
            left: self.left.location, right: self.right.location, mode: mode, direction: direction,
            compareBy: compareBy, exclude: exclude, trashLocalDeletions: trashes)
    }

    func compared() async throws -> TreeComparison.Result { try await compare(spec, left, right) }

    /// Carries out the plan, in a queue of its own.
    func execute(
        _ plan: TreeComparison.Result, overrides: [SyncOverride] = [], resumes: Bool = true,
        leavingBehind foreign: Set<String> = []
    ) async throws -> SyncOutcome {
        var outcome: SyncOutcome?
        try await withEngine(resumes: resumes) { engine in
            outcome = try await engine.end(of: engine.start(plan, overrides: overrides), leavingBehind: foreign)
        }
        return try #require(outcome)
    }

    /// The journal is in a folder of its own, which is removed afterwards.
    func withEngine(resumes: Bool = true, _ body: (SyncTestEngine) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SyncTestEngine(sides: self, directory: directory, resumes: resumes)
        try await engine.open()
        do { try await body(engine) } catch {
            await engine.stop()
            throw error
        }
        await engine.stop()
    }
}

/// A real queue with a real journal. It can be lost at a chosen call, and opened again.
actor SyncTestEngine {
    private let sides: Synced
    private let directory: URL
    private let resumes: Bool
    private let sessions: SyncSessions
    private let conflicts = Recorder<Conflict>()
    private let decisions = Recorder<Int>()
    private var queue: TransferQueue?

    init(sides: Synced, directory: URL, resumes: Bool) {
        self.sides = sides
        self.directory = directory
        self.resumes = resumes
        sessions = SyncSessions([sides.left, sides.right])
    }

    func open() async throws {
        var settings = EngineSettings()
        settings.resumesInterruptedTransfers = resumes
        queue = try await TransferQueue.open(
            directory: directory, engineBuild: "1", systemBootedAt: .distantPast, sessions: sessions,
            settings: settings, clock: .system, performer: SyncPerformer(),
            retry: RetryPolicy(stallLimit: nil, jitter: { 0.001 }),
            onJobChange: { [decisions] in decisions.append($0.counters.pendingDecisions) },
            onConflict: { [conflicts] in conflicts.append($0) })
    }

    func opened() throws -> TransferQueue { try #require(queue) }

    func start(_ plan: TreeComparison.Result, overrides: [SyncOverride] = []) async throws -> JobID {
        let job = try SyncExecution.job(
            for: plan.plan, entries: plan.entries,
            spec: JobSpec(operation: .syncExecution(plan: plan.plan.id, overrides: overrides)))
        return try await opened().submit(job.spec, items: job.items, sync: plan.plan.spec)
    }

    /// Returns when the job has ended. Nothing was ever asked, and no temporary file is left.
    func end(of id: JobID, leavingBehind foreign: Set<String> = []) async throws -> SyncOutcome {
        let job = try await job(id) { $0.isTerminal }
        #expect(conflicts.values.isEmpty)
        #expect(decisions.values.allSatisfy { $0 == 0 })
        for side in [sides.left, sides.right] {
            #expect(!side.hooks.hasUnusedRules)
            let left = try await side.held().keys.filter {
                $0.hasSuffix(FileName.partSuffix) || $0.hasSuffix(FileName.oldSuffix)
            }
            #expect(Set(left).subtracting(foreign).isEmpty)
        }
        let items = try await items(of: id)
        #expect(items.allSatisfy { $0.conflict == nil })
        return SyncOutcome(job: job, items: items)
    }

    /// Returns when `isReached`.
    @discardableResult
    func job(_ id: JobID, until isReached: (JobState) -> Bool) async throws -> Job {
        while true {
            if let job = try await opened().jobs().first(where: { $0.id == id }), isReached(job.state) { return job }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func items(of id: JobID) async throws -> [JobItem] {
        var items: [JobItem] = []
        var page = 0
        while true {
            let next = try await opened().items(of: id, page: page)
            items += next.items
            guard next.hasMore else { return items }
            page += 1
        }
    }

    func retry(_ id: JobID) async throws { try await opened().retryFailed(id) }
    func pause(_ id: JobID) async throws { try await opened().pause(id) }
    func resume(_ id: JobID) async throws { try await opened().resume(id) }

    func setConnected(_ isConnected: Bool) async throws {
        sessions.setConnected(isConnected, sides.right.id)
        try await opened().sessionsChanged()
    }

    /// The engine is lost at this call: nothing that it does from then on reaches a side or the journal.
    func lose(_ moment: Moment, _ call: SideCall, on side: SyncedSide, number: Int = 1) {
        side.hooks.on(moment, call, number: number) {
            self.sides.left.hooks.isLost = true
            self.sides.right.hooks.isLost = true
            try await self.opened().halt(DatabaseError(code: 13))
            throw VFSError.connectionLost
        }
    }

    /// Returns when the engine has been lost, and `change` has been made, and another one goes on.
    func reopen(after change: () async throws -> Void = {}) async throws {
        while !sides.left.hooks.isLost { try await Task.sleep(for: .milliseconds(2)) }
        while try await opened().haltError == nil { try await Task.sleep(for: .milliseconds(2)) }
        try await opened().waitUntilStopped()
        try await change()
        sides.left.hooks.isLost = false
        sides.right.hooks.isLost = false
        try await open()
    }

    func stop() async {
        await queue?.halt(DatabaseError(code: 13))
        await queue?.waitUntilStopped()
    }
}

extension TreeComparison.Result {
    /// The entries that something is done for.
    var actions: [String: SyncPlanEntry.Action] {
        Dictionary(uniqueKeysWithValues: entries.filter { $0.action != .skip }.map { ($0.name, $0.action) })
    }

    func override(_ name: String, _ action: SyncPlanEntry.Action) throws -> SyncOverride {
        SyncOverride(entryIndex: try entry(name).index, action: action)
    }

    func entry(_ name: String) throws -> SyncPlanEntry { try #require(entries.first { $0.name == name }) }
}

extension SyncPlanEntry {
    fileprivate var name: String { relativePath.map(\.display).joined(separator: "/") }
}
