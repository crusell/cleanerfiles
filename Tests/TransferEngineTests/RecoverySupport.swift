import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

// The harness of `Unit_Transfer_Recovery`: an engine is cut off at a chosen point, as if its process had been killed, and
// another one goes on with the same journal and the same files.

private let serverID = FileSystemID.connection(UUID())
private let chunk = 4
/// The same for every run, so that two runs that are cut off in the same state have equal journals.
let recoveryJobID = JobID()
/// Of the sources. What is at the destination before the job is older.
let recoveryDate = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
private let oldDate = Timestamp(seconds: 900_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

// MARK: Cutting off

/// Counts what an engine does to files and to its journal, and stops all of it at one point.
final class Cut: Sendable {
    struct Progress: Sendable {
        var isCut = false
        var changes: [Job] = []
        var conflicts: [Conflict] = []

        func ends(of id: JobID) -> [Job] { changes.filter { $0.id == id && $0.state.isTerminal } }
    }

    private struct State {
        var count = 0
        var place: String?
        /// Those that change nothing about what the next engine finds: something else was to follow, and did not.
        var repeats: Set<Int> = []
        var hasChanged = true
        var running = 0
        var calls = 0
    }

    let progress = Watched(Progress())
    /// Nil if the engine is not cut off.
    private let number: Int?
    private let state = Mutex(State())

    init(at number: Int? = nil) { self.number = number }

    /// The points it has passed at which the files or the journal were not what they were at the one before.
    var points: [Int] { state.withLock { state in (0..<state.count).filter { !state.repeats.contains($0) } } }
    /// The point at which it was cut off. Nil if it was not.
    var place: String? { state.withLock { $0.place } }
    /// Calls to a file system that have not returned, without listings.
    var running: Int { state.withLock { $0.running } }
    /// Calls that reached a file system.
    var calls: Int { state.withLock { $0.calls } }

    /// One of the points. False from the one on at which the engine is cut off.
    @discardableResult
    func pass(_ place: @autoclosure () -> String, isChange: Bool = false) -> Bool {
        let (goesOn, isNow) = state.withLock { state in
            guard state.place == nil else { return (false, false) }
            if isChange { state.hasChanged = true }
            if !state.hasChanged { state.repeats.insert(state.count) }
            defer {
                state.count += 1
                state.hasChanged = false
            }
            guard state.count == number else { return (true, false) }
            state.place = place()
            return (false, true)
        }
        if isNow { progress.update { $0.isCut = true } }
        return goesOn
    }

    /// A call to a file system. After the cut it throws, and has no effect. The engine has to await it, unless it is a
    /// listing: that reads in a task of its stream, which can end after the one that has cancelled it.
    fileprivate func call<Result>(
        _ name: String? = nil, isListing: Bool = false, _ body: () async throws -> Result
    ) async throws -> Result {
        if let name, !pass("before \(name)") { throw VFSError.connectionLost }
        try state.withLock { state in
            guard state.place == nil else { throw VFSError.connectionLost }
            state.calls += 1
            if !isListing { state.running += 1 }
        }
        defer { if !isListing { state.withLock { $0.running -= 1 } } }
        let result = try await body()
        if let name, !pass("after \(name)", isChange: true) { throw VFSError.connectionLost }
        return result
    }
}

/// The files as one engine sees them.
private struct CutFileSystem: FileSystem {
    let wrapped: InMemoryFileSystem
    let cut: Cut
    /// As between two volumes.
    let refusesRenameBetweenFolders: Bool
    let hidesSizes: Bool
    /// Called when something has changed at one of the paths.
    let didChange: @Sendable (FileSystemID, [VFSPath]) async -> Void
    /// Called with the id that a sink says for its path.
    let didName: @Sendable (FileSystemID, VFSPath, String) -> Void

    var id: FileSystemID { wrapped.id }

    private func change<Result>(
        _ name: String, _ paths: VFSPath..., body: () async throws -> Result
    ) async throws -> Result {
        try await cut.call("\(name) \(paths.map(\.text).joined(separator: " > "))") {
            let result = try await body()
            // In a task of its own: that of the engine can be cancelled, and then nothing could be read.
            await Task { await didChange(id, paths) }.value
            return result
        }
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await cut.call { try await wrapped.capabilities(at: path) }
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let entries = try await cut.call(isListing: true) { try await wrapped.entries(directory) }
                    if !entries.isEmpty { continuation.yield(entries) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await cut.call { try await wrapped.stat(path, followSymlinks: followSymlinks) }
    }

    func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }

    /// Points of their own, because the journal does not say that an item is being verified.
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        Source(
            wrapped: try await cut.call("reading \(path.text)") { try await wrapped.openRead(path, offset: offset) },
            cut: cut)
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await cut.call("checksum \(path.text)") { try await wrapped.checksum(path, algorithm: algorithm) }
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        let keepsParts = try await wrapped.capabilities(at: path).sinkPublishesAtomically
        var options = options
        if hidesSizes { options.expectedSize = nil }
        let opened = Mutex<(any ByteSink)?>(nil)
        do {
            return try await change("openWrite", path) { [options] in
                let sink = try await wrapped.openWrite(path, options: options)
                opened.withLock { $0 = sink }
                if let id = await sink.uploadID { didName(self.id, path, id) }
                return Sink(wrapped: sink, path: path, fileSystem: self, keepsParts: keepsParts)
            }
        } catch {
            // The server has the upload all the same.
            if keepsParts { await opened.withLock({ $0 })?.abort() }
            throw error
        }
    }

    func createDirectory(_ path: VFSPath) async throws {
        try await change("createDirectory", path) { try await wrapped.createDirectory(path) }
    }

    func remove(_ path: VFSPath) async throws {
        try await change("remove", path) { try await wrapped.remove(path) }
    }

    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await change("remove", path) { try await wrapped.remove(path, isDirectory: isDirectory) }
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await change("rename", from, to) {
            if refusesRenameBetweenFolders, from.parent != to.parent {
                // As macOS does: first it says that the name is taken.
                if !overwrite, (try? await wrapped.stat(to, followSymlinks: false)) != nil {
                    throw VFSError.alreadyExists(to)
                }
                throw VFSError.unsupported(operation: "rename")
            }
            try await wrapped.rename(from, to: to, overwrite: overwrite)
        }
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await change("setAttributes", path) { try await wrapped.setAttributes(path, changes) }
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await change("copyWithin", from, to) {
            try await wrapped.copyWithinFileSystem(from, to: to, progress: progress)
        }
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await cut.call { try await wrapped.freeSpace(at: path) }
    }

    func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await change("trash", path) { try await wrapped.trash(path) }
    }

    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await cut.call("removeMany") { try await wrapped.removeMany(paths) }
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await cut.call { try await wrapped.resumableWriteOffset(path, uploadID: uploadID) }
    }

    func createSymlink(at path: VFSPath, target: String) async throws {
        try await change("createSymlink", path) { try await wrapped.createSymlink(at: path, target: target) }
    }

    private struct Source: ByteSource {
        let wrapped: any ByteSource
        let cut: Cut

        func read(upTo count: Int) async throws -> Data? { try await cut.call { try await wrapped.read(upTo: count) } }
        func close() async { await wrapped.close() }
    }

    private struct Sink: ByteSink {
        let wrapped: any ByteSink
        let path: VFSPath
        let fileSystem: CutFileSystem
        let keepsParts: Bool

        func write(_ data: Data) async throws {
            try await fileSystem.change("write", path) {
                try await wrapped.write(data)
                if let id = await wrapped.uploadID { fileSystem.didName(fileSystem.id, path, id) }
            }
        }

        func finish() async throws {
            try await fileSystem.change("finish", path) { try await wrapped.finish() }
        }

        /// A process that was killed aborts nothing. But the parts that the server has are there without this call too.
        func abort() async {
            if fileSystem.cut.pass("before abort \(path.text)") {
                await wrapped.abort()
                await Task { await fileSystem.didChange(fileSystem.id, [path]) }.value
                fileSystem.cut.pass("after abort \(path.text)", isChange: true)
            } else if keepsParts {
                await wrapped.abort()
            }
        }

        var leavesGap: Bool { get async { await wrapped.leavesGap } }
        var uploadID: String? { get async { await wrapped.uploadID } }
    }
}

// MARK: Scenarios

/// An action of an item with one of the steps that the journal can have for it.
struct ActionStep: Hashable, Sendable, CustomStringConvertible {
    var action: JobItem.Action
    var step: TransferItem.Step

    var description: String { "\(action.rawValue)/\(step.rawValue)" }

    /// Every step that the engine can write for an item with `action`.
    static func steps(of action: JobItem.Action) -> Set<TransferItem.Step> {
        // Nothing makes such items.
        if action == .removeSource { return [] }
        return Set(TransferItem.Step.allCases.filter { actions(with: $0)?.contains(action) ?? true })
    }

    /// Nil for all of them. A new step does not compile before it is here, and then the matrix has to meet it.
    private static func actions(with step: TransferItem.Step) -> Set<JobItem.Action>? {
        switch step {
        case .none: nil
        case .replacing, .copied, .published: [.copy, .moveByRename]
        case .madeFolder, .continuing: [.copy]
        // Only read: nothing writes it before batch rename (transfers.md section 20.3).
        case .renamedToTemp: [.rename]
        }
    }
}

/// A place on one of the two sides.
struct Spot: Hashable, Sendable {
    enum Side: Sendable { case near, server }

    var side: Side
    var path: String

    static func near(_ path: String) -> Spot { Spot(side: .near, path: path) }
    static func server(_ path: String) -> Spot { Spot(side: .server, path: path) }

    var location: Location { get throws { try .at(path, on: fileSystem) } }
    fileprivate var fileSystem: FileSystemID { side == .near ? .local : serverID }
}

/// What has to be true of one file or link at every moment.
struct Watch: Sendable {
    /// Of a move.
    var source: Spot?
    var final: Spot
    /// The names that keep both can give instead.
    var others: [Spot] = []
    var old: Node?
    /// The user has decided that the old one goes before the new one comes.
    var losesOld = false
    var new: Node
}

struct RecoveryScenario: Sendable, CustomTestStringConvertible {
    var name: String
    var near = Capabilities.inMemoryDefault
    var server = Capabilities.inMemoryDefault
    /// What is below `from` has the date of the new files, and everything else that of the old ones.
    var tree: [Spot: Node] = [:]
    var spec: JobSpec
    /// What the user answers. Any other question is one too many.
    var answers: [ConflictKind: ConflictDecision] = [:]
    var refusesRenameBetweenFolders = false
    /// The server learns the size of a file only with its last byte, so an upload begins with its first whole part.
    var hidesSizes = false
    /// Where another client has started an upload of the same file, and left it.
    var foreignUploads: [Spot] = []
    var removesMany = false
    var watches: [Watch] = []
    /// An item that an earlier engine has left in the journal. Without it the job is submitted.
    var recorded: TransferItem?
    /// What the journal says at the cuts, all taken together.
    var steps: Set<ActionStep>
    var exceptions: [Exception] = []
    /// Whether it matters that the Mac has restarted too: then nothing that was being copied can be trusted.
    var hasPartialData = true

    var testDescription: String { name }
}

/// Where a move that was cut off cannot tell whether it has made what has the final name. It then asks, or keeps both
/// if that is the policy. No file is lost or incomplete.
struct Exception: Sendable {
    var source: Spot
    /// What has the final name then.
    var made: Spot
    /// The second copy that exists in the end.
    var copy: Spot
    var asks: Bool

    fileprivate func isAbout(_ item: TransferItem?) -> Bool { (try? made.location) == item?.target }
}

struct Question: Sendable, Equatable, CustomStringConvertible {
    var kind: ConflictKind
    /// Nil if the test has expected it whether the engine is cut off or not.
    var exception: Spot?

    var description: String { "\(kind.rawValue) \(exception?.path ?? "")" }
}

// MARK: Running

/// What the journal says while no engine has it open.
struct JournalRecord: Sendable {
    var job: JobState
    var steps: [ActionStep]
    /// Of the items, in the same order.
    var sources: [Location?]
    /// The ids of the uploads that items have claimed. Nil if the journal has only the claim.
    var uploads: [String?]
    /// All of it.
    var dump: String

    init(_ directory: URL) throws {
        let database = try Database(path: directory.appendingPathComponent(Journal.fileName).path)
        defer { database.close() }
        func texts(_ sql: String) throws -> [[String]] {
            try database.run(sql).map { $0.map(Self.text) }
        }
        let state = try #require(try texts("SELECT state FROM jobs").first?.first)
        job = try #require(JobState(rawValue: state))
        steps = try texts("SELECT action, step FROM items ORDER BY id").map {
            ActionStep(
                action: try #require(JobItem.Action(rawValue: $0[0])),
                step: try #require(TransferItem.Step(rawValue: $0[1])))
        }
        sources = try database.run("SELECT source FROM items ORDER BY id").map {
            guard case .blob(let data) = $0[0] else { return nil }
            return try JSONDecoder().decode(Location.self, from: data)
        }
        uploads = try database.run("SELECT upload_id FROM items WHERE direct_partial = 1").map {
            if case .text(let id) = $0[0] { id } else { nil }
        }
        dump = try ["meta", "jobs", "job_specs", "items", "pending_dirs"].map {
            try texts("SELECT * FROM \($0)").map { $0.joined(separator: "|") }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private static func text(_ value: Database.Value) -> String {
        switch value {
        case .null: "-"
        case .integer(let number): "\(number)"
        case .real(let number): "\(number)"
        case .text(let text): text
        case .blob(let data): String(data: data, encoding: .utf8) ?? data.base64EncodedString()
        }
    }
}

/// Both trees, with the dates of the files and folders that have one of the two that the test has given.
struct Trees: Equatable, Sendable {
    var nodes: [Spot: Node] = [:]
    /// The lengths of the unfinished uploads that the engines have started, by their final names.
    var uploads: [Spot: [UInt64]] = [:]
    var dates: [Spot: String] = [:]

    /// What must not stay.
    var temporaries: [String] {
        (nodes.keys.map(\.path).filter { path in
            [".cfmpart", ".cfmold", ".cfmmark"].contains { path.hasSuffix($0) }
        } + uploads.keys.map { "upload to \($0.path)" }).sorted()
    }

    var dump: String {
        let places = Set(nodes.keys).union(uploads.keys).sorted { ($0.path, "\($0.side)") < ($1.path, "\($1.side)") }
        return places.map { "\($0) \(text(of: $0)) \(uploads[$0] ?? [])" }.joined(separator: "\n")
    }

    private func text(of place: Spot) -> String {
        let node =
            switch nodes[place] {
            case .file(let data)?: "\"\(String(decoding: data, as: UTF8.self))\""
            case let node?: "\(node)"
            case nil: "nothing"
            }
        return node + (dates[place].map { " \($0)" } ?? "")
    }

    func difference(from other: Trees) -> String? {
        if self == other { return nil }
        let places = Set(nodes.keys).union(other.nodes.keys).union(uploads.keys).sorted { $0.path < $1.path }
        return places.filter { text(of: $0) != other.text(of: $0) || uploads[$0] != other.uploads[$0] }.map {
            "\($0.side) \($0.path): \(text(of: $0)) \(uploads[$0] ?? []) instead of \(other.text(of: $0)) \(other.uploads[$0] ?? [])"
        }.joined(separator: "; ")
    }
}

/// The states that engines have left so far.
final class Seen: Sendable {
    private let states = Mutex<Set<String>>([])

    func isNew(_ state: String) -> Bool { states.withLock { $0.insert(state).inserted } }
}

/// What became of a job whose engines were cut off.
struct RecoveryOutcome: Sendable {
    struct Loss: Sendable {
        /// Where the engine was cut off. Nil if it had ended the job before.
        var place: String?
        /// Where to cut it off, if it was not.
        var points: [Int]
        /// What it left.
        var record: JournalRecord
        var trees: Trees
        /// All that the next engine finds.
        var state: String { record.dump + "\n\n" + trees.dump }
    }

    var losses: [Loss] = []
    var questions: [Question] = []
    /// What the last engine told the app, and what the journal has.
    var ends: [Job] = []
    var job: Job
    var items: [TransferItem] = []
    var trees = Trees()
    /// Whether an engine has started an upload that has an id.
    var hasUploads = false
    var violations: [String] = []
}

/// The files of one run, which no cut touches.
private struct World: Sendable {
    let near: InMemoryFileSystem
    let server: InMemoryFileSystem
    let scenario: RecoveryScenario
    let violations = Recorder<String>()

    struct Upload: Hashable, Sendable {
        var place: Spot
        var id: String
    }

    /// Those that the engines have started, some more than once.
    private let uploads = Recorder<Upload>()
    private let foreignUploads: [Upload]
    /// Two parts of a new file.
    private static let foreignParts = Data("new cont".utf8)

    init(_ scenario: RecoveryScenario) async throws {
        self.scenario = scenario
        near = InMemoryFileSystem(capabilities: scenario.near, partSize: chunk)
        server = InMemoryFileSystem(
            id: serverID, capabilities: scenario.server, partSize: chunk)
        for fileSystem in [near, server] {
            for folder in ["from", "to"] { try await fileSystem.createDirectory(path(folder)) }
        }
        for (place, node) in scenario.tree.sorted(by: { $0.key.path < $1.key.path }) {
            let (fileSystem, path) = (place.side == .near ? near : server, try path(place.path))
            switch node {
            case .file(let data):
                let date = place.path.hasPrefix("from/") ? recoveryDate : oldDate
                try await fileSystem.writeFile(path, data, options: WriteOptions(mode: .create, modified: date))
            case .directory: try await fileSystem.createDirectory(path)
            case .link(let target): try await fileSystem.createSymlink(at: path, target: target)
            case .unreadable: preconditionFailure("Not made from a tree")
            }
        }
        var foreign: [Upload] = []
        for place in scenario.foreignUploads {
            let sink = try await (place.side == .near ? near : server).openWrite(
                path(place.path), options: WriteOptions(mode: .truncate))
            try await sink.write(Self.foreignParts)
            await sink.abort()
            foreign.append(Upload(place: place, id: try #require(await sink.uploadID)))
        }
        foreignUploads = foreign
        // Last, because what is made in a folder changes its date.
        for (place, node) in scenario.tree where node == .directory {
            try await self[place.side].setAttributes(
                path(place.path), AttributeChanges(modified: place.path.hasPrefix("from/") ? recoveryDate : oldDate))
        }
    }

    var hasUploads: Bool { !uploads.values.isEmpty }

    subscript(side: Spot.Side) -> InMemoryFileSystem { side == .near ? near : server }

    /// What was being written on this Mac has its length, but not its content.
    func losePower() async throws {
        for case (let path, .file(let data)) in try await near.tree() where path.hasSuffix(".cfmpart") {
            let lost = Data(repeating: UInt8(ascii: "?"), count: data.count)
            try await near.writeFile(TransferEngineTests.path(path), lost, options: WriteOptions(mode: .truncate))
        }
    }

    func trees() async throws -> Trees {
        var result = Trees()
        for side in [Spot.Side.near, .server] {
            for (path, node) in try await self[side].tree() {
                let place = Spot(side: side, path: path)
                result.nodes[place] = node
                if case .link = node { continue }
                let date = try await self[side].stat(TransferEngineTests.path(path), followSymlinks: false).modified
                if date == recoveryDate { result.dates[place] = "new" }
                if date == oldDate { result.dates[place] = "old" }
            }
        }
        for upload in Set(uploads.values) {
            guard let length = try await length(of: upload) else { continue }
            result.uploads[upload.place] = ((result.uploads[upload.place] ?? []) + [length]).sorted()
        }
        for upload in foreignUploads where try await length(of: upload) != UInt64(Self.foreignParts.count) {
            violations.append("the upload of another client to \(upload.place.path) has changed")
        }
        return result
    }

    private func length(of upload: Upload) async throws -> UInt64? {
        try await self[upload.place.side].resumableWriteOffset(path(upload.place.path), uploadID: upload.id)
    }

    private func node(at place: Spot) async -> Node? {
        try? await self[place.side].node(at: path(place.path))
    }

    /// Looks only at the files that the change can have touched: another item can be in the middle of the others.
    func check(_ fileSystem: FileSystemID, _ paths: [VFSPath]) async {
        for watch in scenario.watches {
            guard let final = try? watch.final.location, let name = final.path.components.last,
                let folder = final.path.parent, let old = try? folder.appending(name.oldName),
                let temporary = try? folder.appending(name.partName)
            else { continue }
            var own = [final.path, old, temporary].map { ($0, final.fileSystem) }
            for place in watch.others + [watch.source].compactMap(\.self) {
                if let location = try? place.location { own.append((location.path, location.fileSystem)) }
            }
            let isTouched = own.contains { path, id in
                id == fileSystem && paths.contains { path.components.starts(with: $0.components) }
            }
            guard isTouched else { continue }
            // Other items go on meanwhile. What this change has done wrong is still there at the next look.
            var problem = await problem(watch, old)
            for _ in 0..<3 where problem != nil { problem = await self.problem(watch, old) }
            if let problem { violations.append(problem) }
        }
    }

    private func problem(_ watch: Watch, _ old: VFSPath) async -> String? {
        let current = await node(at: watch.final)
        if current != watch.new, current != watch.old {
            let isAside = await node(at: Spot(side: watch.final.side, path: old.text)) == watch.old
            if current != nil || !isAside && !watch.losesOld { return "\(watch.final.path) is \(describe(current))" }
        }
        guard let source = watch.source, await node(at: source) != watch.new else { return nil }
        for place in [watch.final] + watch.others where await node(at: place) == watch.new { return nil }
        return "\(source.path) is gone, and there is no copy"
    }

    private func describe(_ node: Node?) -> String {
        if case .file(let data)? = node { return "\"\(String(decoding: data, as: UTF8.self))\"" }
        return node.map { "\($0)" } ?? "gone"
    }

    /// The pool of one engine.
    func sessions(_ cut: Cut) async throws -> FakeSessions {
        let seen = [near, server].map {
            CutFileSystem(
                wrapped: $0, cut: cut, refusesRenameBetweenFolders: scenario.refusesRenameBetweenFolders,
                hidesSizes: scenario.hidesSizes, didChange: check,
                didName: { [uploads] id, path, upload in
                    let place = Spot(side: id == .local ? .near : .server, path: path.text)
                    uploads.append(Upload(place: place, id: upload))
                })
        }
        let sessions = FakeSessions(seen)
        for fileSystem in seen {
            sessions.setStatus(
                of: fileSystem.id, slots: fileSystem.id == .local ? nil : 1, canRemoveMany: scenario.removesMany)
        }
        return sessions
    }
}

/// Lets three runs of a scenario go on at a time. The suite makes thousands of them, and each blocks a thread of Swift's
/// pool while it opens and closes journals: all scenarios at once left the other tests hardly a turn. Three take no
/// longer than all.
actor RecoveryTurns {
    static let shared = RecoveryTurns()

    private var free = 3
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    func giveBack() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}

extension RecoveryScenario {
    /// Cuts one engine after the other off at the points `cuts`, and lets the last one finish the job. A point that an
    /// engine does not reach leaves it to end the job, after which it is lost like the others.
    ///
    /// Nil if the last loss left what an earlier run in `seen` has left too: the next engine would do the same again.
    func run(
        cuts: [Int], hasRestarted: Bool = false, seen: Seen? = nil
    ) async throws -> RecoveryOutcome? {
        let world = try await World(self)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Self.makeJournal(in: directory)
        if let recorded { try record(recorded, in: directory) }

        var losses: [RecoveryOutcome.Loss] = []
        var lost: [(cut: Cut, calls: Int)] = []
        for (index, number) in cuts.enumerated() {
            let cut = Cut(at: number)
            let isFirst = index == 0 && recorded == nil
            let queue = try await makeQueue(in: directory, world, cut, hasRestarted: hasRestarted, submits: isFirst)
            do {
                if isFirst {
                    try await queue.submit(spec, id: recoveryJobID)
                } else {
                    try await queue.restore()
                    try await queue.raiseConflictsAgain()
                }
                if try await queue.jobs().first?.state.isTerminal != true { try await finish(queue, cut) }
            } catch  where cut.place != nil {
                // Cut off while it restored, or while it took an answer.
            }
            // Awaits every task, and closes the journal.
            await queue.loseEngine()
            #expect(await queue.hasNoTask)
            #expect(cut.running == 0, "a call of a lost engine has not returned")
            lost.append((cut, cut.calls))
            losses.append(
                RecoveryOutcome.Loss(
                    place: cut.place, points: cut.points, record: try JournalRecord(directory),
                    trees: try await world.trees()))
        }
        if hasRestarted { try await world.losePower() }
        if let seen, let state = losses.last?.state, !seen.isNew(state) { return nil }

        let last = Cut()
        let queue = try await TransferQueue.open(
            directory: directory, engineBuild: "1", systemBootedAt: hasRestarted ? .distantFuture : .distantPast,
            sessions: world.sessions(last), settings: EngineSettings(), clock: ManualClock().engineClock,
            performer: DataPath(chunkSize: chunk), retry: RetryPolicy(stallLimit: nil, jitter: { 1 }),
            onJobChange: { job in last.progress.update { $0.changes.append(job) } },
            onConflict: { conflict in last.progress.update { $0.conflicts.append(conflict) } },
            openingHook: { try Self.saveTime($0, $1) })
        try await queue.raiseConflictsAgain()
        let isOver = losses.last?.record.job.isTerminal == true
        let questions = isOver ? [] : try await finish(queue, last)
        #expect(await queue.wait { $0.isEmpty })
        let job = try #require(try await queue.jobs().first)
        let items = try await queue.items(of: recoveryJobID)
        await queue.loseEngine()
        for (cut, calls) in lost { #expect(cut.calls == calls, "a lost engine has gone on") }
        let trees = try await world.trees()
        return RecoveryOutcome(
            losses: losses, questions: questions, ends: last.progress.value.ends(of: recoveryJobID), job: job,
            items: items, trees: trees, hasUploads: world.hasUploads,
            violations: world.violations.values)
    }

    private func record(_ item: TransferItem, in directory: URL) throws {
        var job = TransferJob(
            id: recoveryJobID, spec: spec, queuePosition: 1, groupID: nil,
            createdAt: Date(timeIntervalSinceReferenceDate: 0))
        job.add(item)
        job.finishExpansion()
        let journal = try Journal(directory: directory, engineBuild: "1")
        try journal.add(job, items: [item])
        journal.close()
    }

    /// An empty one of an earlier run: to copy it is faster than to make its tables each time.
    private static func makeJournal(in directory: URL) throws {
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: attributes)
        try emptyJournal.get().write(to: directory.appendingPathComponent(Journal.fileName))
    }

    /// No disk loses its power here and nobody else opens the file, and there are thousands of openings that would wait
    /// for the disk and make a file for the locks.
    private static func saveTime(_ stage: OpeningStage, _ database: Database) throws {
        switch stage {
        case .connected: try database.execute("PRAGMA locking_mode = EXCLUSIVE")
        case .migrated: break
        case .marked: try database.execute("PRAGMA fullfsync = OFF")
        }
    }

    private static let emptyJournal = Result {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Journal(directory: directory, engineBuild: "1", now: ManualClock().engineClock.date).close()
        return try Data(contentsOf: directory.appendingPathComponent(Journal.fileName))
    }
}

extension RecoveryScenario {
    /// An engine that `cut` can cut off, also at each write to its journal. `TransferQueue.open` has no place for that.
    /// If it `submits` the job, only what follows the first write counts: before that there is no job.
    private func makeQueue(
        in directory: URL, _ world: World, _ cut: Cut, hasRestarted: Bool, submits: Bool
    ) async throws -> TransferQueue {
        let clock = ManualClock().engineClock
        var database: Database?
        let journal = try Journal(
            directory: directory, engineBuild: "1", systemBootedAt: hasRestarted ? .distantFuture : .distantPast,
            now: clock.date,
            openingHook: {
                try Self.saveTime($0, $1)
                database = $1
            })
        try database?.execute("PRAGMA synchronous = OFF")
        var isCounted = !submits
        journal.beforeWrite = {
            defer { isCounted = true }
            if isCounted, !cut.pass("before a write") { throw DatabaseError(code: 13) }
        }
        journal.afterWrite = { cut.pass("after a write", isChange: true) }
        return TransferQueue(
            journal: journal, sessions: try await world.sessions(cut), settings: EngineSettings(), clock: clock,
            performer: DataPath(chunkSize: chunk), retry: RetryPolicy(stallLimit: nil, jitter: { 1 }),
            onJobChange: { job in cut.progress.update { $0.changes.append(job) } },
            onConflict: { conflict in cut.progress.update { $0.conflicts.append(conflict) } })
    }

    /// Answers the questions of a job until it has ended or the engine is cut off. Returns the questions.
    @discardableResult
    private func finish(_ queue: TransferQueue, _ cut: Cut) async throws -> [Question] {
        var questions: [Question] = []
        var count = 0
        while true {
            await cut.progress.wait { [count] in
                $0.isCut || $0.conflicts.count > count || !$0.ends(of: recoveryJobID).isEmpty
            }
            try Task.checkCancellation()
            let now = cut.progress.value
            guard !now.isCut, now.conflicts.count > count else { return questions }
            let conflict = now.conflicts[count]
            count += 1
            let item = try await queue.items(of: recoveryJobID).first { $0.item.id == conflict.itemID }
            // Asked before `raiseConflictsAgain` and again after it: one of the two is not open any more.
            guard item?.item.state == .needsDecision else { continue }
            let exception = conflict.kind == .fileExists ? exceptions.first { $0.isAbout(item) } : nil
            let answer = exception == nil ? answers[conflict.kind] : .keepBoth
            questions.append(Question(kind: conflict.kind, exception: exception?.made))
            try await queue.resolveConflict(
                ConflictResolution(
                    jobID: recoveryJobID, itemID: conflict.itemID,
                    decision: answer ?? unexpectedAnswer(conflict.kind), applyToAll: false))
        }
    }

    /// Loses nothing.
    private func unexpectedAnswer(_ kind: ConflictKind) -> ConflictDecision {
        kind == .partialExists ? .startOver : .keepBoth
    }
}

extension TransferQueue {
    fileprivate var hasNoTask: Bool { active.values.allSatisfy { $0.task == nil } }
}
