import EngineProtocol
import VFS

/// The items of one job that could run now, apart from slots, connections and destinations.
package struct Lane: Hashable, Sendable {
    package var source: FileSystemID?
    package var destination: FileSystemID?
    /// Of a deletion of a sync: where its counterpart is looked at. That takes no transfer slot.
    package var counterpart: FileSystemID?
    /// For the operations on single entries, which take no transfer slot (transfers.md section 6.7).
    package var usesBrowseSession: Bool
    /// Files that are copied from one place of a connection to another. Where that does one thing at a time, a run
    /// takes two transfer slots (transfers.md section 4.1).
    package var copiesWithin: Bool

    package init(_ item: TransferItem) {
        source = item.item.source?.fileSystem
        destination = item.item.destination?.fileSystem
        counterpart = item.expectation?.counterpart?.fileSystem
        usesBrowseSession =
            switch item.item.action {
            case .rename, .makeDirectory, .createFile, .createSymlink, .setAttributes: true
            case .copy, .moveByRename, .removeSource, .delete, .trash: false
            }
        copiesWithin =
            if case .connection = source, source == destination {
                item.item.action == .copy && item.item.kind == .file
            } else {
                false
            }
    }

    /// The distinct ones, `.local` included. All of them have to be connected.
    package var fileSystems: Set<FileSystemID> {
        Set([source, destination, counterpart].compactMap(\.self))
    }

    /// Those on which a run takes a transfer slot and opens a session of its own.
    package var transferFileSystems: Set<FileSystemID> {
        usesBrowseSession ? [] : Set([source, destination].compactMap(\.self))
    }
}

extension TransferItem {
    fileprivate var isDeletionOfOneEntry: Bool { item.action == .delete && item.kind != .directory }

    /// `removeMany` can do it, if the file system has that. What a sync deletes is looked at again one by one.
    var isRemovalOfOneEntry: Bool { isDeletionOfOneEntry && expectation == nil }

    /// What a sync deletes, which waits until everything else of the job has ended (transfers.md section 18.6).
    var isSyncDeletion: Bool { expectation != nil && (item.action == .delete || item.action == .trash) }

    /// It can be written under a temporary name, also when a rename turns out to be impossible.
    var isCopyOfOneEntry: Bool {
        item.kind != .directory && (item.action == .copy || item.action == .moveByRename)
    }
}

/// The ready items of one job, by lane, so that a blocked connection is passed over as a whole.
package struct ReadyItems: Sendable {
    /// Small files run in batches (transfers.md section 4.3).
    package static let smallFile: UInt64 = 256 * 1024
    package static let batchItems = 64
    package static let batchBytes: UInt64 = 16 * 1024 * 1024
    /// The most items of one `removeMany` (transfers.md section 6.6).
    package static let removalItems = 1000

    private struct Entry: Sendable {
        var id: JobItemID
        /// Counts for a batch. Zero for a file or link to delete, whose size does not matter. Nil for all but these and
        /// small files.
        var smallSize: UInt64?
        var isRemoval: Bool
    }

    /// Each lane is sorted by id and is not empty. A slice gives up its front without moving the rest.
    private var queues: [Lane: ArraySlice<Entry>] = [:]

    package init() {}

    package var isEmpty: Bool { queues.isEmpty }

    /// Those that hold items.
    package var lanes: [Lane] { Array(queues.keys) }

    /// Inserting an id twice changes nothing.
    package mutating func insert(_ item: TransferItem) {
        let value = item.item
        let isSmall = value.kind == .file && value.state == .pending && value.size <= Self.smallFile
        let entry = Entry(
            id: value.id, smallSize: item.isDeletionOfOneEntry ? 0 : isSmall ? value.size : nil,
            isRemoval: item.isRemovalOfOneEntry)
        Self.insert(entry, into: &queues[Lane(item), default: []])
    }

    package mutating func remove(_ id: JobItemID, in lane: Lane) {
        guard var queue = queues.removeValue(forKey: lane) else { return }
        let index = Self.index(of: id, in: queue)
        if index < queue.endIndex, queue[index].id == id {
            if index == queue.startIndex { queue.removeFirst() } else { queue.remove(at: index) }
        }
        if !queue.isEmpty { queues[lane] = queue }
    }

    /// What one run performs.
    package struct Batch: Sendable, Equatable {
        package var ids: [JobItemID] = []
        /// All of them are files and links that one call of `removeMany` deletes.
        package var removesMany: Bool
    }

    /// Takes the item with the lowest id among the allowed lanes and, if it is a small file or a file or link to
    /// delete, those that follow it in its lane, up to a full batch. In a lane that `removesMany`, files and links to
    /// delete are taken together instead, up to `removalItems`. `claim` is asked once for each item, in order. An item
    /// it refuses is taken out and does not end the batch, so the result can be empty. Nil means that nothing is
    /// allowed.
    package mutating func take(
        from allowed: (Lane) -> Bool, removesMany: (Lane) -> Bool, claim: (JobItemID) -> Bool
    ) -> Batch? {
        let first = queues.compactMap { lane, queue in allowed(lane) ? queue.first.map { (lane, $0) } : nil }
            .min { $0.1.id < $1.1.id }
        guard let (lane, head) = first, var queue = queues.removeValue(forKey: lane) else { return nil }
        let removesMany = removesMany(lane)
        var run = Batch(removesMany: removesMany && head.isRemoval)
        var bytes: UInt64 = 0
        var next: Entry? = head
        while let entry = next {
            queue.removeFirst()
            if claim(entry.id) {
                run.ids.append(entry.id)
                bytes += entry.smallSize ?? 0
            }
            next = queue.first.flatMap { following in
                guard (removesMany && following.isRemoval) == run.removesMany else { return nil }
                if run.removesMany { return run.ids.count < Self.removalItems ? following : nil }
                guard head.smallSize != nil, run.ids.count < Self.batchItems, let size = following.smallSize,
                    bytes + size <= Self.batchBytes
                else { return nil }
                return following
            }
        }
        if !queue.isEmpty { queues[lane] = queue }
        return run
    }

    /// Ids nearly always arrive in increasing order.
    private static func insert(_ entry: Entry, into queue: inout ArraySlice<Entry>) {
        guard let last = queue.last, last.id >= entry.id else { return queue.append(entry) }
        let index = index(of: entry.id, in: queue)
        if queue[index].id != entry.id { queue.insert(entry, at: index) }
    }

    /// Where `id` is, or where it belongs.
    private static func index(of id: JobItemID, in queue: ArraySlice<Entry>) -> Int {
        var low = queue.startIndex
        var high = queue.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if queue[middle].id < id {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
