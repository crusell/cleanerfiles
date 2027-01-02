import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private let server = FileSystemID.connection(UUID())
private let other = FileSystemID.connection(UUID())

private func item(
    _ id: JobItemID, size: UInt64 = 1, kind: JobItem.Kind = .file, action: JobItem.Action = .copy,
    state: JobItem.State = .pending, from source: FileSystemID? = .local, to destination: FileSystemID? = server
) -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: JobID(), kind: kind, action: action,
            source: source.map { Location(fileSystem: $0, path: .root) },
            destination: destination.map { Location(fileSystem: $0, path: .root) }, size: size, bytesDone: 0,
            state: state, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false,
            verification: .notRun, warnings: [], previousAttributes: nil))
}

private func ready(_ items: [TransferItem]) -> ReadyItems {
    var ready = ReadyItems()
    for item in items { ready.insert(item) }
    return ready
}

private func takeAll(_ ready: inout ReadyItems, removesMany: Bool = false) -> [[JobItemID]] {
    var runs: [[JobItemID]] = []
    while !ready.isEmpty {
        guard let run = ready.take(from: { _ in true }, removesMany: { _ in removesMany }, claim: { _ in true })
        else { break }
        runs.append(run.ids)
    }
    return runs
}

@Suite(.tags(.unit))
struct Unit_Transfer_SchedulerReadyItems {
    private let small = ReadyItems.smallFile
    private let large = ReadyItems.smallFile + 1

    @Test func aLaneIsTheFileSystemsOfAnItem() {
        let copy = Lane(item(1, from: .local, to: server))
        #expect(copy.source == .local)
        #expect(copy.destination == server)
        #expect(copy.fileSystems == [.local, server])
        let delete = Lane(item(2, action: .delete, from: server, to: nil))
        #expect(delete.destination == nil)
        #expect(delete.fileSystems == [server])
        #expect(Lane(item(3, from: server, to: server)).fileSystems == [server])
        #expect(Lane(item(4, action: .makeDirectory, from: nil, to: nil)).fileSystems == [])
        #expect(copy != delete)
    }

    @Test func onlyFilesThatAreCopiedWithinAConnectionHaveALaneOfTheirOwn() {
        #expect(Lane(item(1, from: server, to: server)).copiesWithin)
        #expect(!Lane(item(1, from: .local, to: server)).copiesWithin)
        #expect(!Lane(item(1, from: server, to: other)).copiesWithin)
        #expect(!Lane(item(1, from: .local, to: .local)).copiesWithin)
        for action in [JobItem.Action.moveByRename, .rename, .delete] {
            #expect(!Lane(item(1, action: action, from: server, to: server)).copiesWithin)
        }
        for kind in [JobItem.Kind.directory, .symlink] {
            #expect(!Lane(item(1, kind: kind, from: server, to: server)).copiesWithin)
        }
        let archive = FileSystemID.archive(container: Location(fileSystem: server, path: .root))
        #expect(!Lane(item(1, from: archive, to: archive)).copiesWithin)
    }

    @Test func onlySingleEntriesUseTheBrowseSession() {
        let all: [JobItem.Action] = [
            .copy, .moveByRename, .removeSource, .delete, .trash, .rename, .makeDirectory, .createFile, .createSymlink,
            .setAttributes,
        ]
        let single: Set<JobItem.Action> = [.rename, .makeDirectory, .createFile, .createSymlink, .setAttributes]
        for action in all {
            let lane = Lane(item(1, action: action, from: .local, to: server))
            #expect(lane.usesBrowseSession == single.contains(action), "\(action)")
            #expect(lane.fileSystems == [.local, server])
            #expect(lane.transferFileSystems == (single.contains(action) ? [] : [.local, server]))
        }
    }

    // MARK: Bulk removal

    private func delete(_ id: JobItemID, size: UInt64 = 1 << 20, kind: JobItem.Kind = .file) -> TransferItem {
        item(id, size: size, kind: kind, action: .delete, from: server, to: nil)
    }

    @Test func filesAndLinksAreRemovedAThousandAtATime() {
        let items = (1...2500).map { delete($0, kind: $0.isMultiple(of: 3) ? .symlink : .file) }
        var many = ready(items)
        #expect(takeAll(&many, removesMany: true).map(\.count) == [1000, 1000, 500])
        // One by one, but in one run: their size does not matter.
        var single = ready(Array(items.prefix(70)))
        #expect(takeAll(&single).map(\.count) == [64, 6])
    }

    @Test func onlyDeletesThatFollowEachOtherAreRemovedTogether() {
        var ready = ready([
            delete(1), delete(2, size: 1), delete(3, kind: .directory), delete(4),
            item(5, action: .trash, from: server, to: nil), item(6, action: .trash, from: server, to: nil),
            delete(7, size: 1),
        ])
        #expect(takeAll(&ready, removesMany: true) == [[1, 2], [3], [4], [5, 6], [7]])
    }

    // MARK: Order and batches

    @Test func theLimitsAreThoseOfTheDesign() {
        #expect(ReadyItems.smallFile == 262_144)
        #expect(ReadyItems.batchItems == 64)
        #expect(ReadyItems.batchBytes == 16_777_216)
    }

    @Test func theLowestIDGoesFirstAcrossLanes() {
        var ready = ready([
            item(5, size: large, to: server), item(2, size: large, to: other), item(9, size: large, to: other),
            item(3, size: large, to: server), item(1, size: large, to: server),
        ])
        #expect(Set(ready.lanes) == [Lane(item(0, to: server)), Lane(item(0, to: other))])
        #expect(takeAll(&ready) == [[1], [2], [3], [5], [9]])
        #expect(ready.isEmpty)
        #expect(ready.lanes == [])
    }

    @Test func aBlockedLaneIsPassedOver() {
        var ready = ready([item(1, to: server), item(2, to: other), item(3, to: server)])
        let taken = ready.take(from: { $0.destination != server }, removesMany: { _ in false }, claim: { _ in true })
        #expect(taken?.ids == [2])
        #expect(ready.lanes == [Lane(item(0, to: server))])

        let nothing = ready.take(
            from: { _ in false },
            removesMany: { _ in false },
            claim: { id in
                Issue.record("asked for \(id)")
                return true
            })
        #expect(nothing == nil)
        #expect(takeAll(&ready) == [[1, 3]])
    }

    @Test func anEmptyQueueGivesNothing() {
        var ready = ReadyItems()
        #expect(ready.isEmpty)
        #expect(ready.take(from: { _ in true }, removesMany: { _ in false }, claim: { _ in true }) == nil)
    }

    @Test func insertingAnIDTwiceChangesNothing() {
        var ready = ready([item(1), item(3), item(2)])
        for id: JobItemID in [1, 2, 3] { ready.insert(item(id, size: large)) }
        #expect(takeAll(&ready) == [[1, 2, 3]])
    }

    @Test func anItemCanBeRemoved() {
        var ready = ready([item(1), item(2), item(3), item(4, to: other)])
        let lane = Lane(item(0))
        ready.remove(2, in: lane)
        ready.remove(9, in: lane)
        ready.remove(1, in: Lane(item(0, to: other)))  // not in that lane
        ready.remove(4, in: Lane(item(0, to: other)))
        #expect(ready.lanes == [lane])
        #expect(takeAll(&ready) == [[1, 3]])
        ready.remove(1, in: lane)
        #expect(ready.isEmpty)
    }

    @Test(arguments: [(63, [63]), (64, [64]), (65, [64, 1])])
    func aBatchHasAtMost64Items(count: Int, runs: [Int]) {
        // One byte each, so the item limit is the one that binds.
        var ready = ready((1...count).map { item(JobItemID($0)) })
        #expect(takeAll(&ready).map(\.count) == runs)
    }

    // 64 files of 256 KiB are exactly 16 MiB. So the byte limit can be reached but never binds before the item limit:
    // the 65th file is refused by both.
    @Test(arguments: [
        (63, UInt64(0), [63]),  // 256 KiB below
        (64, UInt64(1), [64]),  // one byte below
        (64, UInt64(0), [64]),  // at 16 MiB
        (65, UInt64(0), [64, 1]),  // 256 KiB above
    ])
    func aBatchHasAtMost16MiB(count: Int, short: UInt64, runs: [Int]) {
        var ready = ready((1...count).map { item(JobItemID($0), size: $0 == 1 ? small - short : small) })
        #expect(takeAll(&ready).map(\.count) == runs)
    }

    @Test(arguments: [
        (UInt64(0), [[1, 2, 3]]), (ReadyItems.smallFile, [[1, 2, 3]]), (ReadyItems.smallFile + 1, [[1], [2], [3]]),
    ])
    func aFileOfAtMost256KiBIsSmall(size: UInt64, runs: [[JobItemID]]) {
        var ready = ready((1...3).map { item($0, size: size) })
        #expect(takeAll(&ready) == runs)
    }

    @Test(arguments: [JobItem.Action.delete, .rename])
    func smallFilesAreBatchedWhateverTheyDo(action: JobItem.Action) {
        var ready = ready((1...3).map { item($0, action: action, from: server, to: nil) })
        #expect(takeAll(&ready) == [[1, 2, 3]])
    }

    @Test(arguments: [
        item(3, size: ReadyItems.smallFile + 1), item(3, size: 0, kind: .directory), item(3, size: 0, kind: .symlink),
        item(3, state: .paused),
    ])
    func anythingElseEndsTheBatchAndStays(third: TransferItem) {
        var ready = ready([item(1), item(2), third, item(4), item(5)])
        #expect(takeAll(&ready) == [[1, 2], [3], [4, 5]])
    }

    @Test func otherLanesDoNotJoinABatch() {
        var ready = ready([item(1), item(2, to: other), item(3), item(4, to: other), item(5)])
        #expect(takeAll(&ready) == [[1, 3, 5], [2, 4]])
    }

    @Test func refusedItemsAreParkedAndTheBatchGoesOn() {
        var ready = ready((1...70).map { item($0) })
        var asked: [JobItemID] = []
        let taken = ready.take(
            from: { _ in true },
            removesMany: { _ in false },
            claim: { id in
                asked.append(id)
                return id != 1 && id != 3
            })
        // Refused items take no place in the batch.
        #expect(taken?.ids == [2] + Array(4...66))
        #expect(asked == Array(1...66))
        #expect(takeAll(&ready) == [Array(67...70)])
    }

    @Test func aBatchCanBeRefusedWhole() {
        var ready = ready([item(1), item(2), item(3, size: large), item(4)])
        let taken = ready.take(from: { _ in true }, removesMany: { _ in false }, claim: { _ in false })
        #expect(taken?.ids == [])
        #expect(takeAll(&ready) == [[3], [4]])
    }

    @Test func aRefusedLargeFileIsParkedAlone() {
        var ready = ready([item(1, size: large), item(2)])
        let taken = ready.take(from: { _ in true }, removesMany: { _ in false }, claim: { _ in false })
        #expect(taken?.ids == [])
        #expect(takeAll(&ready) == [[2]])
    }

    @Test func tenThousandItemsComeOutInOrderHoweverTheyWentIn() {
        var ready = ReadyItems()
        // Every second id first, so that half of them go in between others.
        for id in stride(from: JobItemID(2), through: 10_000, by: 2) { ready.insert(item(id)) }
        for id in stride(from: JobItemID(1), through: 9_999, by: 2) { ready.insert(item(id)) }
        let runs = takeAll(&ready)
        #expect(runs.count == 157)
        #expect(runs.flatMap { $0 } == Array(1...10_000))
    }
}
