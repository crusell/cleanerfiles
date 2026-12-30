import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

/// The copy of one item, with a `save` that records the details in order as the queue would journal them.
struct ItemCopySetup: Sendable {
    var source: any FileSystem
    var destination: any FileSystem
    let from: VFSPath
    let to: VFSPath
    var kind = JobItem.Kind.file
    var policy = ConflictPolicy.ask
    var removesSource = false
    /// Changes what the job asks for.
    var asks: @Sendable (inout JobSpec) -> Void = { _ in }
    var quarantinesDownloads = true
    var resumesAutomatically = true
    /// Those of the item when the run starts.
    var details: ItemDetails
    /// What the user chose for all conflicts of a kind.
    var remembered: [ConflictKind: ConflictDecision] = [:]
    /// What ended the run before this one, if the queue has recorded it.
    var lastError: VFSError?
    /// Another item of the folder has the same name but for the case.
    var collides = false
    var control = RunControl(speedLimit: nil)
    /// Runs before the details are recorded. An error means that they are not.
    var beforeSave: @Sendable (ItemDetails) async throws -> Void = { _ in }
    private(set) var saved = Recorder<ItemDetails>()

    init(source: any FileSystem, _ from: VFSPath, destination: any FileSystem, _ to: VFSPath) {
        self.source = source
        self.from = from
        self.destination = destination
        self.to = to
        details = ItemDetails(runningItem())
    }

    /// As the queue holds it: with the details that were saved last.
    var item: TransferItem {
        var item = runningItem(
            .copy, kind, from: Location(fileSystem: source.id, path: from),
            to: Location(fileSystem: destination.id, path: to))
        item.removeSourceAfter = removesSource
        item.apply(saved.values.last ?? details)
        return lastError.map { item.failed(with: $0) } ?? item
    }

    func run(chunkSize: Int = ItemCopy.chunkSize) async throws -> ItemDetails {
        var spec = JobSpec(
            operation: .copy(sources: [], destinationDirectory: Location(fileSystem: destination.id, path: .root)),
            conflictPolicy: policy)
        asks(&spec)
        let work = ItemWork(
            item: item, phase: .start, spec: spec, source: source, destination: destination, control: control,
            save: { [beforeSave, saved] details in
                try await beforeSave(details)
                saved.append(details)
            }, rememberedChoices: remembered, collidesWithSibling: { [collides] _ in collides },
            quarantinesDownloads: quarantinesDownloads, resumesAutomatically: resumesAutomatically)
        return try await ItemCopy(work, removesSource: removesSource, chunkSize: chunkSize).run()
    }

    func discard() async throws {
        try await ItemCopy.discard(item, on: destination)
    }

    /// The same item in a new run, from what was saved last.
    func again() -> ItemCopySetup {
        var next = self
        next.details = item.details
        next.control = RunControl(speedLimit: nil)
        next.beforeSave = { _ in }
        next.saved = Recorder()
        return next
    }
}

/// One item with its file systems, performed directly.
struct Performing: Sendable {
    var item: TransferItem
    var source: (any FileSystem)?
    var destination: (any FileSystem)?
    /// Only the operations on single entries read the spec, and what looks for the sources of the job.
    var operation = JobSpec.Operation.delete(targets: [])
    var policy = ConflictPolicy.ask
    /// Changes what the job asks for.
    var asks: @Sendable (inout JobSpec) -> Void = { _ in }
    /// What the user chose for all conflicts of a kind.
    var remembered: [ConflictKind: ConflictDecision] = [:]
    /// Another item of the folder has the same name but for the case. It is told whether the case counts.
    var collides: @Sendable (_ ignoringCase: Bool) -> Bool = { _ in false }
    var willReplaceFolder: @Sendable (Location) async throws -> Void = { _ in }
    var hasSkippedChildren = false
    var hasFailedChildren = false
    var control = RunControl(speedLimit: nil)
    /// Runs before the details are recorded. An error means that they are not.
    var beforeSave: @Sendable (ItemDetails) async throws -> Void = { _ in }
    private(set) var saved = Recorder<ItemDetails>()

    init(
        _ action: JobItem.Action, _ kind: JobItem.Kind = .file, from: (any FileSystem, String)? = nil,
        to: (any FileSystem, String)? = nil, size: UInt64 = 0
    ) throws {
        let location = { (end: (any FileSystem, String)?) in
            try end.map { Location(fileSystem: $0.0.id, path: try path($0.1)) }
        }
        item = runningItem(action, kind, from: try location(from), to: try location(to), size: size)
        source = from?.0
        destination = to?.0
    }

    @discardableResult
    func run(_ phase: ItemWork.Phase = .start, chunkSize: Int = ItemCopy.chunkSize) async throws -> ItemDetails {
        var spec = JobSpec(operation: operation, conflictPolicy: policy)
        asks(&spec)
        let work = ItemWork(
            item: item, phase: phase, spec: spec, source: source,
            destination: destination, control: control,
            save: { [beforeSave, saved] details in
                try await beforeSave(details)
                saved.append(details)
            }, rememberedChoices: remembered, collidesWithSibling: collides, willReplaceFolder: willReplaceFolder,
            hasSkippedChildren: hasSkippedChildren, hasFailedChildren: hasFailedChildren)
        return try await DataPath(chunkSize: chunkSize).perform(work)
    }

    /// As the queue holds it: with the details that were saved last.
    var savedItem: TransferItem {
        var item = item
        if let last = saved.values.last { item.apply(last) }
        return item
    }

    /// The same item in a new run, from what was saved last. `error` is what the queue has recorded of this one.
    func again(after error: VFSError? = nil) -> Performing {
        var next = self
        next.item = savedItem
        if let error { next.item = next.item.failed(with: error) }
        next.control = RunControl(speedLimit: nil)
        next.beforeSave = { _ in }
        next.saved = Recorder()
        return next
    }

    /// The same item after the engine or, if `distrusted`, the Mac has stopped: no error was recorded.
    func recovered(distrusted: Bool = false) -> Performing {
        var next = again()
        next.item.wasInterrupted = true
        next.item.distrustsPartialData = distrusted
        return next
    }

    /// The same item after the user has answered.
    func decided(
        _ kind: ConflictKind, _ decision: ConflictDecision?, isAboutOldFile: Bool = false
    ) -> Performing {
        var next = again()
        var details = ItemDetails(next.item)
        details.conflict = JobItem.ItemConflict(kind: kind, decision: decision, isAboutOldFile: isAboutOldFile)
        next.item.apply(details)
        return next
    }

    func discard() async throws {
        try await DataPath().discard(savedItem, on: try #require(destination))
    }
}

extension TransferItem {
    fileprivate var details: ItemDetails { ItemDetails(self) }

    /// The same item with this `lastError`.
    fileprivate func failed(with error: VFSError) -> TransferItem {
        var item = item
        item.lastError = error
        return TransferItem(
            item: item, parentItemID: parentItemID, tempName: tempName, sourceSnapshot: sourceSnapshot, step: step,
            attempts: attempts, removeSourceAfter: removeSourceAfter, isDirectPartial: isDirectPartial,
            uploadID: uploadID, wasInterrupted: wasInterrupted, distrustsPartialData: distrustsPartialData)
    }
}

/// The conflict that `body` ends with.
func raised<Success>(
    _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Success
) async throws -> ConflictOutcome {
    var outcome: ConflictOutcome?
    do { _ = try await body() } catch let raised as ConflictOutcome { outcome = raised }
    return try #require(outcome, comment, sourceLocation: sourceLocation)
}

extension ConflictOutcome {
    /// The kind that the user is asked about.
    var askedKind: ConflictKind? {
        if case .ask(let kind, _, _, _, _) = self { kind } else { nil }
    }

    /// Whether the user may choose to go on from what is there.
    var offersResume: Bool {
        if case .ask(_, _, _, let canResume, _) = self { canResume } else { false }
    }

    /// The name of what the user is asked about.
    var askedName: String? {
        if case .ask(_, _, let destination, _, _) = self { destination?.name.display } else { nil }
    }

    var canResume: Bool {
        if case .ask(_, _, _, let canResume, _) = self { canResume } else { false }
    }

    var isAboutOldFile: Bool {
        if case .ask(_, _, _, _, let isAboutOldFile) = self { isAboutOldFile } else { false }
    }
}

/// An item as the queue holds it when it starts.
func runningItem(
    _ action: JobItem.Action = .copy, _ kind: JobItem.Kind = .file, from: Location? = nil, to: Location? = nil,
    size: UInt64 = 0, id: JobItemID = 1
) -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: UUID(), kind: kind, action: action, source: from, destination: to, size: size,
            bytesDone: 0, state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
            wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
}

func capabilities(_ change: (inout Capabilities) -> Void) -> Capabilities {
    var capabilities = Capabilities.inMemoryDefault
    change(&capabilities)
    return capabilities
}

/// A file system with the folders `from` and `to`.
func fromAndTo(
    _ id: FileSystemID = .local, _ capabilities: Capabilities = .inMemoryDefault, partSize: Int = 64 * 1024
) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(id: id, capabilities: capabilities, partSize: partSize)
    try await fileSystem.createDirectory(path("from"))
    try await fileSystem.createDirectory(path("to"))
    return fileSystem
}

func bytes(_ count: Int, seed: UInt64) -> Data {
    SeededContent(seed: seed).bytes(at: 0, count: count)
}

/// Where the data of an unfinished copy is kept.
enum Partial: Sendable, CaseIterable {
    case temporaryFile
    /// The parts of an upload to a sink that publishes on finish.
    case upload

    var capabilities: Capabilities {
        TransferEngineTests.capabilities { $0.sinkPublishesAtomically = self == .upload }
    }

    /// How much there is of `/to/file`. Nil if there is nothing.
    func length(on destination: InMemoryFileSystem) async throws -> UInt64? {
        switch self {
        case .temporaryFile: try await destination.content("to/.file.cfmpart").map { UInt64($0.count) }
        case .upload: try await destination.resumableWriteOffset(path("to/file"))
        }
    }
}

extension FileSystem {
    func put(_ data: Data, at text: String) async throws {
        try await writeFile(path(text), data, options: WriteOptions(mode: .truncate))
    }

    func put(_ data: Data, at text: String, _ modified: Timestamp) async throws {
        try await put(data, at: text)
        try await setAttributes(path(text), AttributeChanges(modified: modified))
    }

    /// The unfinished upload that another client leaves for `text`. Returns its id.
    func leaveUpload(_ data: Data, at text: String, mode: WriteOptions.Mode = .truncate) async throws -> String {
        let sink = try await openWrite(path(text), options: WriteOptions(mode: mode))
        try await sink.write(data)
        await sink.abort()
        return try #require(await sink.uploadID)
    }

    /// Nil if nothing is there.
    func content(_ text: String) async throws -> Data? {
        do { return try await readAll(path(text)) } catch VFSError.notFound { return nil }
    }

    func names(in text: String) async throws -> [String] {
        try await entries(path(text)).map(\.name.display)
    }
}
