import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private let server = FileSystemID.connection(UUID())
private let other = FileSystemID.connection(UUID())

/// How many runs of `priority` can still be started. The ledger is a copy, so nothing is kept.
private func room(for priority: JobPriorityClass, in ledger: SlotLedger) -> Int {
    var ledger = ledger
    var count = 0
    while ledger.hasGlobalSlot(for: priority), count < 100 {
        ledger.take(priority, on: [])
        count += 1
    }
    return count
}

@Suite(.tags(.unit))
struct Unit_Transfer_SchedulerSlots {
    @Test(arguments: [1, 4, 8]) func exactlyTheSettingOfOrdinaryRunsFit(runningItems: Int) {
        var ledger = SlotLedger(runningItems: runningItems)
        for number in 0..<runningItems {
            // The two ordinary classes share the slots.
            let priority: JobPriorityClass = number.isMultiple(of: 2) ? .user : .sync
            #expect(ledger.hasGlobalSlot(for: priority))
            ledger.take(priority, on: [.local])
        }
        #expect(!ledger.hasGlobalSlot(for: .user))
        #expect(!ledger.hasGlobalSlot(for: .sync))
        #expect(room(for: .interactive, in: ledger) == 1)
    }

    @Test func anInteractiveRunUsesTheReservedSlotFirst() {
        var ledger = SlotLedger(runningItems: 4)
        ledger.take(.interactive, on: [])
        #expect(room(for: .user, in: ledger) == 4)
        ledger.take(.interactive, on: [])
        #expect(room(for: .user, in: ledger) == 3)
    }

    @Test(arguments: [(Int.min, 1), (0, 1), (1, 1), (8, 8), (9, 8), (Int.max, 8)])
    func theSettingIsKeptInItsRange(set: Int, kept: Int) {
        #expect(SlotLedger(runningItems: set).runningItems == kept)
        var ledger = SlotLedger(runningItems: 4)
        ledger.runningItems = set
        #expect(ledger.runningItems == kept)
    }

    @Test func aLowerSettingStopsNothingThatRuns() {
        var ledger = SlotLedger(runningItems: 4)
        for _ in 0..<4 { ledger.take(.user, on: []) }
        ledger.runningItems = 2
        #expect(!ledger.hasGlobalSlot(for: .user))
        for _ in 0..<2 { ledger.release(.user, on: []) }
        #expect(!ledger.hasGlobalSlot(for: .user))
        ledger.release(.user, on: [])
        #expect(ledger.hasGlobalSlot(for: .user))
    }

    @Test func eachConnectionHasItsOwnLimit() {
        var ledger = SlotLedger(runningItems: 8)
        ledger.take(.user, on: [.local, server])
        #expect(ledger.hasTransferSlots(on: server, limit: 2))
        ledger.take(.interactive, on: [server, other])
        #expect(!ledger.hasTransferSlots(on: server, limit: 2))
        #expect(ledger.hasTransferSlots(on: server, limit: 3))
        #expect(ledger.hasTransferSlots(on: other, limit: 2))
        #expect(!ledger.hasTransferSlots(on: other, limit: 1))
        #expect(ledger.hasTransferSlots(on: server, limit: nil))
    }

    /// (limit, used, reserved, slots that a run wants, whether it may start)
    @Test(arguments: [
        (4, 0, 0, 2, true), (4, 2, 0, 2, true), (4, 3, 0, 2, false), (4, 3, 0, 1, true), (4, 2, 1, 2, false),
        (2, 0, 0, 2, true), (2, 0, 1, 2, false), (2, 0, 1, 1, true), (2, 1, 0, 2, false),
        // A limit of one is enough for a run that wants two, but only alone.
        (1, 0, 0, 2, true), (1, 1, 0, 2, false), (1, 0, 1, 2, false), (1, 0, 1, 1, false), (1, 2, 0, 1, false),
        (0, 0, 0, 1, false),
    ])
    func aRunThatWantsTwoSlots(limit: Int, used: Int, reserved: Int, slots: Int, mayStart: Bool) {
        var ledger = SlotLedger(runningItems: 8)
        for _ in 0..<used { ledger.take(.user, on: [server]) }
        #expect(ledger.hasTransferSlots(slots, on: server, limit: limit, reserved: reserved) == mayStart)
        #expect(ledger.hasTransferSlots(slots, on: server, limit: nil, reserved: reserved))
    }

    @Test func aRunWithTwoSlotsIsOneItem() {
        var ledger = SlotLedger(runningItems: 2)
        ledger.take(.user, on: [server], slots: 2)
        #expect(ledger.hasGlobalSlot(for: .user))
        #expect(!ledger.hasTransferSlots(on: server, limit: 2))
        ledger.release(.user, on: [server], slots: 2)
        #expect(ledger.hasTransferSlots(2, on: server, limit: 2, reserved: 0))
        #expect(room(for: .user, in: ledger) == 2)
    }

    @Test func releaseGivesBackWhatTakeTook() {
        var ledger = SlotLedger(runningItems: 1)
        ledger.take(.user, on: [server, other])
        ledger.take(.interactive, on: [server])
        #expect(!ledger.hasGlobalSlot(for: .interactive))

        ledger.release(.interactive, on: [server])
        #expect(!ledger.hasTransferSlots(on: server, limit: 1))
        #expect(ledger.hasGlobalSlot(for: .interactive))
        #expect(!ledger.hasGlobalSlot(for: .user))

        ledger.release(.user, on: [server, other])
        #expect(ledger.hasTransferSlots(on: server, limit: 1))
        #expect(ledger.hasTransferSlots(on: other, limit: 1))
        #expect(room(for: .user, in: ledger) == 1)
        #expect(room(for: .interactive, in: ledger) == 2)
    }

    @Test func aRandomSequenceReachesTheLimitsAndNeverPassesThem() {
        var random = SeededGenerator(seed: 1)
        var ledger = SlotLedger(runningItems: 4)
        let limit = 3
        var running: [(priority: JobPriorityClass, on: Set<FileSystemID>)] = []
        var most = (ordinary: 0, total: 0, server: 0, other: 0)
        for _ in 0..<10_000 {
            if !running.isEmpty, Int.random(in: 0..<5, using: &random) < 2 {
                let run = running.remove(at: Int.random(in: running.indices, using: &random))
                ledger.release(run.priority, on: run.on)
            } else {
                let priority = [JobPriorityClass.interactive, .user, .sync].randomElement(using: &random)!
                let on = [[server], [other], [server, other], [.local]].randomElement(using: &random)!
                guard ledger.hasGlobalSlot(for: priority),
                    on.allSatisfy({ ledger.hasTransferSlots(on: $0, limit: $0 == .local ? nil : limit) })
                else { continue }
                ledger.take(priority, on: Set(on))
                running.append((priority, Set(on)))
            }
            most.ordinary = max(most.ordinary, running.count { $0.priority != .interactive })
            most.total = max(most.total, running.count)
            most.server = max(most.server, running.count { $0.on.contains(server) })
            most.other = max(most.other, running.count { $0.on.contains(other) })
        }
        #expect(most.ordinary == 4)
        #expect(most.total == 5)
        #expect(most.server == limit)
        #expect(most.other == limit)
    }
}
