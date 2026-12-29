import EngineProtocol
import TestSupport
import Testing
import TransferEngine

private func item(
    _ id: JobItemID, _ kind: JobItem.Kind = .file, parent: JobItemID? = nil, action: JobItem.Action = .copy,
    state: JobItem.State = .pending
) -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: JobID(), kind: kind, action: action, source: nil, destination: nil, size: 0, bytesDone: 0,
            state: state, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false,
            verification: .notRun, warnings: [], previousAttributes: nil),
        parentItemID: parent)
}

@Suite(.tags(.unit))
struct Unit_Transfer_DirectoryOrder {
    @Test func onlyDirectoriesThatAreCopiedOrDeletedAreExpanded() {
        for kind in [JobItem.Kind.file, .directory, .symlink] {
            for action in [JobItem.Action.copy, .delete, .trash, .moveByRename, .makeDirectory, .setAttributes] {
                let expanded = kind == .directory && (action == .copy || action == .delete)
                #expect(item(1, kind, action: action).isExpanded == expanded, "\(kind) \(action)")
            }
        }
    }

    @Test func aChildWaitsForItsDirectoryUnlessItIsDeleted() {
        #expect(item(1).mayStart(under: nil))
        for state in JobItem.State.allCases {
            let parent = item(1, .directory, state: state)
            #expect(item(2, parent: 1).mayStart(under: parent) == (state == .awaitingChildren), "\(state)")
            #expect(item(2, parent: 1, action: .delete).mayStart(under: parent), "\(state)")
        }
    }

    @Test func nestedDirectoriesFinishFromTheInside() {
        var order = DirectoryOrder()
        let top = item(1, .directory)
        let inner = item(2, .directory, parent: 1)
        let file = item(3, parent: 2)
        order.add([top])
        #expect(!order.mayFinish(1))
        order.add([inner])
        order.listed(1)
        order.add([file])
        order.listed(2)
        #expect(!order.mayFinish(1))
        #expect(!order.mayFinish(2))
        order.ended(file)
        #expect(order.mayFinish(2))
        #expect(!order.mayFinish(1))
        order.ended(inner)
        #expect(order.mayFinish(1))
    }

    @Test func anEmptyDirectoryMayFinishOnceItIsListed() {
        var order = DirectoryOrder()
        order.add([item(1, .directory)])
        #expect(!order.mayFinish(1))
        order.listed(1)
        #expect(order.mayFinish(1))
    }

    @Test func aDirectoryDoesNotFinishBetweenTwoBatches() {
        var order = DirectoryOrder()
        order.add([item(1, .directory)])
        let first = item(2, parent: 1)
        order.add([first])
        order.ended(first)
        #expect(!order.mayFinish(1))
        let second = item(3, parent: 1)
        order.add([second])
        order.listed(1)
        #expect(!order.mayFinish(1))
        order.ended(second)
        #expect(order.mayFinish(1))
    }

    @Test func aChildThatIsAddedAsSkippedDoesNotHoldItsDirectoryOpen() {
        var order = DirectoryOrder()
        order.add([item(1, .directory)])
        order.add([item(2, parent: 1, state: .skipped), item(3, .directory, parent: 1, state: .failed)])
        order.listed(1)
        #expect(order.mayFinish(1))
    }

    @Test func aDirectoryThatFailsBeforeItsChildrenEndLeavesTheRestAlone() {
        var order = DirectoryOrder()
        let top = item(1, .directory)
        let failing = item(2, .directory, parent: 1)
        let child = item(3, parent: 2)
        let sibling = item(4, parent: 1)
        order.add([top, failing, sibling])
        order.listed(1)
        order.add([child])
        order.ended(failing)
        order.ended(child)
        #expect(!order.mayFinish(1))
        order.ended(sibling)
        #expect(order.mayFinish(1))
    }

    /// A directory whose rename becomes copy and remove. Its parent waits for it once, not twice.
    @Test func aDirectoryThatIsReopenedWaitsForItsListingAndItsChildren() {
        var order = DirectoryOrder()
        let moved = item(2, .directory, parent: 1, action: .moveByRename)
        order.add([item(1, .directory), moved])
        order.listed(1)
        #expect(order.mayFinish(2))
        order.reopen(2)
        #expect(!order.mayFinish(2))
        let child = item(3, parent: 2)
        order.add([child])
        order.listed(2)
        #expect(!order.mayFinish(2))
        order.ended(child)
        #expect(order.mayFinish(2))
        #expect(!order.mayFinish(1))
        order.ended(moved)
        #expect(order.mayFinish(1))
    }
}
