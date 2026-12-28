import EngineProtocol
import VFS

/// The items of one job that could run now, apart from slots, connections and destinations.
package struct Lane: Hashable, Sendable {
    package var source: FileSystemID?
    package var destination: FileSystemID?

    package init(_ item: TransferItem) {
        source = item.item.source?.fileSystem
        destination = item.item.destination?.fileSystem
    }

    /// The distinct ones, `.local` included.
    package var fileSystems: Set<FileSystemID> {
        Set([source, destination].compactMap(\.self))
    }
}

/// The ready items of one job, by lane, so that a blocked connection is passed over as a whole.
package struct ReadyItems: Sendable {
    /// Small files run in batches (transfers.md section 4.3).
    package static let smallFile: UInt64 = 256 * 1024
    package static let batchItems = 64
    package static let batchBytes: UInt64 = 16 * 1024 * 1024

    private struct Entry: Sendable {
        var id: JobItemID
        var smallSize: UInt64?  // nil if the item runs alone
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
        let entry = Entry(id: value.id, smallSize: isSmall ? value.size : nil)
        Self.insert(entry, into: &queues[Lane(item), default: []])
    }

    package mutating func remove(_ id: JobItemID, in lane: Lane) {
        guard var queue = queues.removeValue(forKey: lane) else { return }
        let index = Self.index(of: id, in: queue)
        if index < queue.endIndex, queue[index].id == id { queue.remove(at: index) }
        if !queue.isEmpty { queues[lane] = queue }
    }

    /// Takes the item with the lowest id among the allowed lanes and, if it is a small file, the small files that
    /// follow it in its lane, up to a full batch. `claim` is asked once for each item, in order. An item it refuses
    /// is taken out and returned in `parked`, and does not end the batch. `run` can be empty although `parked` is
    /// not; both empty means that nothing is allowed.
    package mutating func take(
        from allowed: (Lane) -> Bool, claim: (JobItemID) -> Bool
    ) -> (run: [JobItemID], parked: [JobItemID]) {
        let first = queues.compactMap { lane, queue in allowed(lane) ? queue.first.map { (lane, $0) } : nil }
            .min { $0.1.id < $1.1.id }
        guard let (lane, head) = first, var queue = queues.removeValue(forKey: lane) else { return ([], []) }
        var run: [JobItemID] = []
        var parked: [JobItemID] = []
        var bytes: UInt64 = 0
        var next: Entry? = head
        while let entry = next {
            queue.removeFirst()
            if claim(entry.id) {
                run.append(entry.id)
                bytes += entry.smallSize ?? 0
            } else {
                parked.append(entry.id)
            }
            next = queue.first.flatMap { following in
                guard head.smallSize != nil, run.count < Self.batchItems, let size = following.smallSize,
                    bytes + size <= Self.batchBytes
                else { return nil }
                return following
            }
        }
        if !queue.isEmpty { queues[lane] = queue }
        return (run, parked)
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
