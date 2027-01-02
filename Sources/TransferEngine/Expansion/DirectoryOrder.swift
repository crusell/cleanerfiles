import EngineProtocol

// The order of execution within a job, apart from discovery order (transfers.md section 3).

extension TransferItem {
    /// Its children become items of their own: a directory with the action `copy` or `delete`. One of a sync is a single
    /// entry until its performer has compared it and hands it over.
    package var isExpanded: Bool {
        item.kind == .directory && (item.action == .copy || item.action == .delete) && expectation == nil
    }

    /// A child waits until its directory exists at the destination, that is until the parent is `awaitingChildren`.
    /// A delete does not wait for its parent. `parent` is nil for a top-level item.
    package func mayStart(under parent: TransferItem?) -> Bool {
        guard let parent, item.action != .delete else { return true }
        return parent.item.state == .awaitingChildren
    }
}

/// When a directory may be finalised: it is listed and all of its children are terminal (transfers.md section 3).
package struct DirectoryOrder: Sendable {
    private var unlisted: Set<JobItemID> = []
    /// Children that are not terminal yet, per directory. No entry means none.
    private var openChildren: [JobItemID: Int] = [:]

    package init() {}

    /// Items as expansion hands them over, or failed ones that are performed again: a directory among them is listed
    /// again. One that is terminal already does not hold its parent open.
    package mutating func add(_ items: [TransferItem]) {
        for item in items where !item.item.state.isTerminal {
            if item.isExpanded { unlisted.insert(item.item.id) }
            if let parent = item.parentItemID { openChildren[parent, default: 0] += 1 }
        }
    }

    package mutating func listed(_ directory: JobItemID) {
        unlisted.remove(directory)
    }

    /// A directory that was added as one that is not expanded has become one, and is still to list. Its parent counts
    /// it already.
    package mutating func reopen(_ directory: JobItemID) {
        unlisted.insert(directory)
    }

    /// `item` has become terminal. Call once per item, and not for one that was terminal when it was added.
    package mutating func ended(_ item: TransferItem) {
        // A directory that fails ends with its listing or its children still open.
        unlisted.remove(item.item.id)
        openChildren[item.item.id] = nil
        // Nil if the parent ended first.
        guard let parent = item.parentItemID, let open = openChildren[parent] else { return }
        openChildren[parent] = open > 1 ? open - 1 : nil
    }

    package func mayFinish(_ directory: JobItemID) -> Bool {
        !unlisted.contains(directory) && openChildren[directory] == nil
    }
}
