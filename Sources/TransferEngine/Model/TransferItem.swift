import EngineProtocol
import VFS

/// An item with the fields that only the engine's journal holds (transfers.md section 2.3).
package struct TransferItem: Sendable, Equatable {
    package enum Step: String, Sendable {
        case none, replacing, copied, renamedToTemp
    }

    /// Change `state` and `bytesDone` only through `TransferJob`, which keeps the counters.
    package var item: JobItem
    package var parentItemID: JobItemID?
    package var tempName: FileName?
    package var sourceSnapshot: Snapshot?  // nil if there is no source or it could not be read
    package var step: Step
    package var attempts: Int
    package var removeSourceAfter: Bool

    package init(
        item: JobItem, parentItemID: JobItemID? = nil, tempName: FileName? = nil, sourceSnapshot: Snapshot? = nil,
        step: Step = .none, attempts: Int = 0, removeSourceAfter: Bool = false
    ) {
        self.item = item
        self.parentItemID = parentItemID
        self.tempName = tempName
        self.sourceSnapshot = sourceSnapshot
        self.step = step
        self.attempts = attempts
        self.removeSourceAfter = removeSourceAfter
    }
}
