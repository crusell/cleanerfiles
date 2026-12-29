import EngineProtocol
import VFS

/// Who holds which slot (transfers.md sections 4.1 and 4.2). It counts; it does not choose.
package struct SlotLedger: Sendable {
    /// The ordinary global slots. A lower value stops nothing that runs.
    package var runningItems: Int {
        didSet { runningItems = Self.inRange(runningItems) }
    }

    private var ordinary = 0
    private var interactive = 0
    private var transfers: [FileSystemID: Int] = [:]

    package init(runningItems: Int) {
        self.runningItems = Self.inRange(runningItems)
    }

    private static func inRange(_ runningItems: Int) -> Int {
        min(max(runningItems, 1), 8)
    }

    /// One slot above `runningItems` serves only the interactive class, and an interactive run uses it first.
    package func hasGlobalSlot(for priority: JobPriorityClass) -> Bool {
        switch priority {
        case .interactive: ordinary + interactive < runningItems + 1
        case .user, .sync: ordinary + max(0, interactive - 1) < runningItems
        }
    }

    /// `limit` is nil if the file system has none of its own.
    package func hasTransferSlot(on fileSystem: FileSystemID, limit: Int?) -> Bool {
        guard let limit else { return true }
        return transfers[fileSystem, default: 0] < limit
    }

    /// `fileSystems` are those on which the run takes a transfer slot.
    package mutating func take(_ priority: JobPriorityClass, on fileSystems: Set<FileSystemID>) {
        count(priority, on: fileSystems, by: 1)
    }

    /// Gives back what `take` took with the same arguments.
    package mutating func release(_ priority: JobPriorityClass, on fileSystems: Set<FileSystemID>) {
        count(priority, on: fileSystems, by: -1)
    }

    private mutating func count(_ priority: JobPriorityClass, on fileSystems: Set<FileSystemID>, by change: Int) {
        if priority == .interactive {
            interactive += change
        } else {
            ordinary += change
        }
        for fileSystem in fileSystems {
            transfers[fileSystem, default: 0] += change
            if transfers[fileSystem] == 0 { transfers[fileSystem] = nil }
        }
    }
}
