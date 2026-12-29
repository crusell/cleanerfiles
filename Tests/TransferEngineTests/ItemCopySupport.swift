import EngineProtocol
import Foundation
import TestSupport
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
    /// Those of the item when the run starts.
    var details: ItemDetails
    var control = RunControl(speedLimit: nil)
    /// Runs before the details are recorded. An error means that they are not.
    var beforeSave: @Sendable (ItemDetails) async throws -> Void = { _ in }
    private(set) var saved = Recorder<ItemDetails>()

    init(source: any FileSystem, _ from: VFSPath, destination: any FileSystem, _ to: VFSPath) {
        self.source = source
        self.from = from
        self.destination = destination
        self.to = to
        details = ItemDetails(Self.newItem(.file, from: nil, to: nil))
    }

    private static func newItem(_ kind: JobItem.Kind, from: Location?, to: Location?) -> TransferItem {
        TransferItem(
            item: JobItem(
                id: 1, jobID: UUID(), kind: kind, action: .copy, source: from, destination: to, size: 0, bytesDone: 0,
                state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
    }

    /// As the queue holds it: with the details that were saved last.
    var item: TransferItem {
        var item = Self.newItem(
            kind, from: Location(fileSystem: source.id, path: from),
            to: Location(fileSystem: destination.id, path: to))
        item.removeSourceAfter = removesSource
        item.apply(saved.values.last ?? details)
        return item
    }

    func run(chunkSize: Int = ItemCopy.chunkSize) async throws -> ItemDetails {
        let work = ItemWork(
            item: item, phase: .start,
            spec: JobSpec(
                operation: .copy(sources: [], destinationDirectory: Location(fileSystem: destination.id, path: .root)),
                conflictPolicy: policy),
            source: source, destination: destination, control: control,
            save: { [beforeSave, saved] details in
                try await beforeSave(details)
                saved.append(details)
            })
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

extension TransferItem {
    fileprivate var details: ItemDetails { ItemDetails(self) }
}
