import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private struct ForeignError: Error {
    let secret = "raw server text"
}

extension FakePerformer.State {
    /// Each directory started before its children and finished after them. In a delete, directories do not start.
    fileprivate func checkDirectories(startFirst: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        var started: [JobItemID: Int] = [:]
        var ended: [JobItemID: Int] = [:]
        var finishes: [JobItemID: Int] = [:]
        for (index, event) in events.enumerated() {
            switch event {
            case .started(let performance) where performance.phase == .finish:
                #expect(finishes.updateValue(index, forKey: performance.id) == nil, sourceLocation: sourceLocation)
            case .started(let performance): started[performance.id] = index
            case .ended(let performance): if performance.phase == .start { ended[performance.id] = index }
            }
        }
        for performance in starts {
            guard let parent = performance.item.parentItemID else { continue }
            let isStart = performance.phase == .start
            if startFirst, isStart {
                #expect(
                    ended[parent] ?? .max < started[performance.id] ?? .min, "\(performance.name) before its directory",
                    sourceLocation: sourceLocation)
            }
            let end = isStart ? ended[performance.id] : finishes[performance.id]
            #expect(
                finishes[parent] ?? .min > end ?? .max, "\(performance.name) after its directory",
                sourceLocation: sourceLocation)
        }
        #expect(started.keys.allSatisfy { startFirst || finishes[$0] == nil }, sourceLocation: sourceLocation)
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Scheduler: SchedulerFixtures {
    // MARK: Slots

    @Test(arguments: [1, 4, 8])
    func asManyItemsRunAsTheSettingSays(limit: Int) async throws {
        try await withQueue(runningItems: limit, performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(20))
            #expect(try await test.queue.names(.running, of: job).count == limit)
            await test.performer.started(limit)
            #expect(test.performer.now.inFlight == limit)

            test.performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.performer.now.starts.map(\.name).sorted() == (0..<20).map { "f\($0)" }.sorted())
            #expect(test.performer.now.most == limit)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test(arguments: [1, 4])
    func asManyItemsRunOnAConnectionAsItHasSlots(limit: Int) async throws {
        try await withQueue(runningItems: 8, performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, slots: limit)
            let job = try await test.queue.submit(spec(), items: files(20, to: far))
            #expect(try await test.queue.names(.running, of: job).count == limit)
            await test.performer.started(limit)
            #expect(test.sessions.usage(of: far) == .init(open: limit, most: limit, total: limit))

            test.performer.releaseAll()
            try await test.end(of: job)
            #expect(test.performer.now.most == limit)
            #expect(test.sessions.usage(of: far) == .init(open: 0, most: limit, total: 20))
        }
    }

    @Test func oneInteractiveItemRunsBesideTheOrdinaryOnes() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let user = try await test.queue.submit(spec(), items: files(6))
            let first = try await test.queue.submit(spec(.interactive), items: files(1, "i"))
            let second = try await test.queue.submit(spec(.interactive), items: files(1, "j"))
            await test.performer.started(5)
            #expect(test.performer.now.inFlight == 5)
            #expect(try await test.queue.names(.running, of: user).count == 4)
            #expect(try await test.queue.names(.running, of: first) == ["i0"])
            #expect(try await test.queue.names(.pending, of: second) == ["j0"])
            #expect(try await test.queue.jobs().map(\.state) == [.running, .running, .queued])

            test.performer.releaseAll()
            for job in [user, first, second] { try await test.end(of: job) }
            #expect(test.performer.now.most == 5)
        }
    }

    @Test func anItemBetweenTwoConnectionsTakesASlotOnBoth() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, slots: 1)
            test.sessions.setStatus(of: further, slots: 1)
            let job = try await test.queue.submit(
                spec(), items: [file("both", from: far, to: further), file("one", from: far), file("two", to: further)])
            #expect(try await test.queue.names(.running, of: job) == ["both"])
            await test.performer.started(1)
            #expect(test.sessions.usage(of: far).open == 1)
            #expect(test.sessions.usage(of: further).open == 1)

            test.performer.release(try #require(test.performer.now.starts.first).id)
            await test.performer.started(3)
            #expect(test.performer.now.inFlight == 2)
            test.performer.releaseAll()
            try await test.end(of: job)
        }
    }

    @Test func anItemWithinOneConnectionTakesOneSlotAndOneSession() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, slots: 2)
            let job = try await test.queue.submit(spec(), items: files(3, from: far, to: far))
            #expect(try await test.queue.names(.running, of: job).count == 2)
            await test.performer.started(2)
            #expect(test.sessions.usage(of: far).open == 2)
            test.performer.releaseAll()
            try await test.end(of: job)
        }
    }

    @Test func aConnectionThatIsNotThereHoldsUpOnlyItsOwnItems() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, isConnected: false)
            let job = try await test.queue.submit(spec(), items: [file("away", to: far), file("here")])
            #expect(try await test.queue.names(.pending, of: job) == ["away"])
            #expect(try await test.queue.names(.running, of: job) == ["here"])
        }
    }

    /// Odd seeds have interactive jobs as well.
    @Test(arguments: 0..<20)
    func theLimitsHoldForAnyMixOfJobs(seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        let limit = Int.random(in: 1...8, using: &random)
        let slots = [far: Int.random(in: 1...4, using: &random), further: Int.random(in: 1...4, using: &random)]
        let classes: [JobPriorityClass] = seed % 2 == 0 ? [.user, .sync] : [.interactive, .user, .sync]
        try await withQueue(runningItems: limit) { test in
            for (fileSystem, slots) in slots { test.sessions.setStatus(of: fileSystem, slots: slots) }
            var jobs: [JobID] = []
            for number in 0..<30 {
                let items = try (0..<Int.random(in: 1...12, using: &random)).map { index in
                    try file(
                        "\(number)-\(index)", from: [.local, far, further].randomElement(using: &random)!,
                        to: [.local, far, further].randomElement(using: &random)!,
                        size: Bool.random(using: &random) ? 1 << 20 : 10)
                }
                jobs.append(try await test.queue.submit(spec(classes.randomElement(using: &random)!), items: items))
            }
            for job in jobs { #expect(try await test.end(of: job).state == .completed) }
            #expect(test.performer.now.most <= limit + (seed % 2 == 0 ? 0 : 1))
            for (fileSystem, slots) in slots {
                #expect(test.sessions.usage(of: fileSystem).most <= slots)
                #expect(test.sessions.usage(of: fileSystem).open == 0)
            }
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func theSpeedLimitIsForRemoteItemsOnly() async throws {
        let performer = FakePerformer { try await $0.control.willWrite(100) }
        try await withQueue(speedLimit: 100, performer: performer) { test in
            // No time passes.
            let local = try await test.queue.submit(spec(), items: files(3))
            #expect(try await test.end(of: local).state == .completed)

            let remote = try await test.queue.submit(spec(), items: files(1, to: far))
            await test.time.waitForSleepers(1)
            test.time.advance(by: .seconds(1))
            #expect(try await test.end(of: remote).state == .completed)
        }
    }

    // MARK: Order and batches

    @Test func theOrderIsClassThenPositionThenItem() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            try await test.queue.submit(spec(), items: files(1, "blocker"))
            try await test.queue.submit(spec(.interactive), items: files(1, "interactiveBlocker"))
            await test.performer.started(2)
            let blockers = test.performer.now.starts

            try await test.queue.submit(spec(.sync), items: files(1, "s"))
            try await test.queue.submit(spec(), items: files(2, "a"))
            let last = try await test.queue.submit(spec(), items: files(1, "b"))
            try await test.queue.submit(spec(.interactive), items: files(1, "i"))
            #expect(try await test.queue.jobs().map(\.queuePosition) == [1, 2, 3, 4, 5, 6])

            test.performer.release(try #require(blockers.first { $0.name == "interactiveBlocker0" }).id)
            await test.performer.started(3)
            test.performer.release(try #require(test.performer.now.starts.last).id)
            test.performer.release(try #require(blockers.first { $0.name == "blocker0" }).id)
            for count in 4...7 {
                await test.performer.started(count)
                test.performer.release(try #require(test.performer.now.starts.last).id)
            }
            #expect(test.performer.now.starts.dropFirst(2).map(\.name) == ["i0", "a0", "a1", "b0", "s0"])
            try await test.end(of: last)
        }
    }

    @Test func smallFilesRunInBatchesOf64WithTwoWritesEach() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(200, to: far, size: 256 * 1024))
            #expect(try await test.queue.names(.running, of: job) == (0..<64).map { "f\($0)" })
            #expect(test.writes.value == 2)

            test.performer.releaseAll()
            #expect(try await test.end(of: job).counters.itemsDone == 200)
            #expect(test.performer.now.starts.map(\.name) == (0..<200).map { "f\($0)" })
            #expect(test.performer.now.most == 1)
            // The job, and for each of the four batches its start and its end.
            #expect(test.writes.value == 1 + 4 * 2)
            #expect(test.sessions.usage(of: far) == .init(open: 0, most: 1, total: 4))
        }
    }

    @Test func aFailureInABatchFailsOnlyThatItem() async throws {
        let performer = FakePerformer { if $0.item.name == "f3" { throw VFSError.readOnly } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(10, size: 10))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            let items = try await test.queue.items(of: job)
            #expect(items.filter { $0.item.state == .failed }.map(\.name) == ["f3"])
            #expect(items[3].item.lastError == .readOnly)
            #expect(items.count { $0.item.state == .done } == 9)
            #expect(test.sessions.usage(of: .local).total == 1)
        }
    }

    @Test func newJobsGoAfterThoseInTheJournal() async throws {
        let recorded = TransferJob(
            id: UUID(), spec: try spec(), queuePosition: 7, groupID: nil,
            createdAt: Date(timeIntervalSinceReferenceDate: 0))
        try await withQueue(recorded: [recorded]) { test in
            for _ in 0..<2 { try await test.queue.submit(spec(), items: files(1)) }
            #expect(try await test.queue.jobs().map(\.queuePosition) == [7, 8, 9])
        }
    }

    // MARK: Directories

    @Test func aCopyCreatesADirectoryBeforeItsChildrenAndFinishesItAfterThem() async throws {
        for seed in UInt64(0)..<20 {
            let tree = TreeBuilder.random(seed: seed)
            let source = try await memory(
                [TreeNode("a", .directory(tree)), small("b"), TreeNode("empty", .directory([]))], listBatchSize: 2)
            try await withQueue(sessions: FakeSessions([source])) { test in
                let job = try await test.queue.submit(copy("a", "b", "empty"))
                let end = try await test.end(of: job)
                #expect(end.state == .completed, "seed \(seed)")
                let items = try await test.queue.items(of: job)
                let directories = items.count { $0.item.kind == .directory }
                #expect(test.performer.now.starts.count == items.count + directories)
                #expect(end.counters.itemsDone == items.count)
                test.performer.now.checkDirectories(startFirst: true)
                #expect(await test.queue.isEmpty)
            }
        }
    }

    @Test func aDeleteRemovesADirectoryAfterItsChildren() async throws {
        for seed in UInt64(0)..<20 {
            let source = try await memory(
                [TreeNode("a", .directory(TreeBuilder.random(seed: seed)))], listBatchSize: 1)
            try await withQueue(sessions: FakeSessions([source])) { test in
                let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [.at("a")])))
                #expect(try await test.end(of: job).state == .completed, "seed \(seed)")
                // Each entry once: a directory has only its finish.
                #expect(
                    try await test.performer.now.starts.map(\.id).sorted()
                        == test.queue.items(of: job).map(\.item.id))
                test.performer.now.checkDirectories(startFirst: false)
                #expect(await test.queue.isEmpty)
            }
        }
    }

    /// The listing of `later` waits until `early` is gone.
    @Test func aDeleteRunsWhileTheListingGoesOn() async throws {
        let performer = FakePerformer()
        let later = try Location.at("a/later").path
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("early"), TreeNode("later", .directory([]))]))]),
            beforeBatch: { path, _ in
                if path == later { await performer.wait { $0.starts.contains { $0.name == "early" } } }
            })
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [.at("a")])))
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.name) == ["early", "later", "a"])
        }
    }

    @Test func aDirectoryThatFailsStopsItsChildrenAndKeepsTheirDestinationsUntilTheyHaveStopped() async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores)
        let directory = try Location.at("a").path
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("child"), small("other")]))], listBatchSize: 1),
            beforeBatch: { _, number in
                guard number == 1 else { return }
                await performer.started(2)
                throw VFSError.permissionDenied(directory)
            })
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a"))
            await performer.started(1)
            performer.release(try #require(performer.now.starts.first).id)
            await performer.started(2)
            let child = try #require(performer.now.starts.last)
            #expect(child.name == "child")

            await performer.cancelled(child.id)
            #expect(performer.now.cancelled[child.id] == .some(.cancel))
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.name) == ["a", "child"])
            #expect(items.allSatisfy { $0.item.state == .failed && $0.item.lastError == .permissionDenied(directory) })
            // Its task has not returned yet.
            #expect(try await test.queue.jobs().first?.state == .running)

            let second = try await test.queue.submit(
                spec(),
                items: [
                    PlannedItem(
                        kind: .file, action: .copy, source: .at("x"), destination: .at("in/a/child", on: far))
                ])
            #expect(try await test.queue.names(.pending, of: second) == ["x"])
            #expect(performer.now.starts.count == 2)

            performer.release(child.id)
            await performer.started(3)
            #expect(performer.now.starts.last?.name == "x")
            #expect(performer.now.most == 1)
            #expect(try await test.end(of: job).state == .failed)
            // The late success of the child counts for nothing.
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.failed, .failed])
            performer.releaseAll()
            #expect(try await test.end(of: second).state == .completed)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func theRestOfABatchRunsAgainWhenOneOfItsItemsIsEnded() async throws {
        let performer = FakePerformer(holds: true)
        let bad = try Location.at("bad").path
        let source = HookedFileSystem(
            wrapped: try await memory(
                [TreeNode("good", .directory([small("g")])), TreeNode("bad", .directory([small("b"), small("c")]))],
                listBatchSize: 1),
            beforeBatch: { path, number in
                guard path == bad, number == 1 else { return }
                await performer.started(3)
                throw VFSError.permissionDenied(path)
            })
        try await withQueue(runningItems: 1, sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("good", "bad"))
            try await test.items(of: job) { $0.contains { $0.name == "b" } }
            for count in 1...2 {
                await performer.started(count)
                performer.release(try #require(performer.now.starts.last).id)
            }
            await performer.started(3)
            let first = try #require(performer.now.starts.last)
            #expect(first.name == "g")

            await performer.cancelled(first.id)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(performer.now.starts.map(\.name) == ["good", "bad", "g", "g", "good"])
            #expect(try await test.queue.names(.failed, of: job) == ["bad", "b"])
            #expect(try await test.queue.names(.done, of: job) == ["good", "g"])
        }
    }

    @Test func aDirectoryThatCannotBeCreatedFailsWithEverythingBelowIt() async throws {
        let performer = FakePerformer { if $0.item.name == "bad" { throw VFSError.readOnly } }
        let tree = TreeNode("bad", .directory([small("x"), TreeNode("sub", .directory([small("y")]))]))
        let source = try await memory([tree, small("good")])
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("bad", "good"))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(performer.now.starts.map(\.name).sorted() == ["bad", "good"])
            for item in try await test.queue.items(of: job) {
                #expect(item.item.state == (item.name == "good" ? .done : .failed))
                #expect(item.item.lastError == (item.name == "good" ? nil : .readOnly))
            }
            #expect(await test.queue.isEmpty)
        }
    }

    // MARK: Destinations

    /// A leftover of an earlier copy of `x` can be a file to copy, and would get mixed up with the new temporary file.
    @Test(arguments: [".x.cfmpart", ".x.cfmold"], [true, false])
    func theTemporaryNamesOfACopyBelongToItsDestination(name: String, copyIsFirst: Bool) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            let names = copyIsFirst ? ["x", name] : [name, "x"]
            let first = try await test.queue.submit(spec(), items: [file("a", as: names[0])])
            let second = try await test.queue.submit(spec(), items: [file("b", as: names[1]), file("c")])
            await performer.started(2)
            #expect(performer.now.starts.map(\.name) == ["a", "c"])
            #expect(try await test.queue.names(.pending, of: second) == ["b"])
            performer.releaseAll()
            #expect(try await test.end(of: first).state == .completed)
            #expect(try await test.end(of: second).state == .completed)
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test func itemsForOneDestinationRunOneAfterTheOther() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let first = try await test.queue.submit(
                spec(), items: [file("a", as: "x", size: 10), file("b", as: "x", size: 10), file("c", size: 10)])
            let second = try await test.queue.submit(spec(), items: [file("d", as: "x")])
            #expect(try await test.queue.names(.running, of: first) == ["a", "c"])
            #expect(try await test.queue.names(.pending, of: second) == ["d"])

            // `a` and `c` are one batch, so `b` waits for both.
            for count in 1...4 {
                await test.performer.started(count)
                #expect(test.performer.now.inFlight == 1)
                test.performer.release(try #require(test.performer.now.starts.last).id)
            }
            #expect(test.performer.now.starts.map(\.name) == ["a", "c", "b", "d"])
            for job in [first, second] { #expect(try await test.end(of: job).state == .completed) }
            #expect(await test.queue.isEmpty)
        }
    }

    /// The second folder has more files than the lister may add before it goes on with the first one.
    @Test func twoLargeFoldersForOneDestinationDoNotWaitForEachOther() async throws {
        let first = TreeNode("p", .directory([TreeNode("sub", .directory([small("x")]))]))
        let second = TreeNode("p", .directory((0..<10_600).map { small("f\($0)") }))
        let source = try await memory([TreeNode("a", .directory([first])), TreeNode("b", .directory([second]))])
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a/p", "b/p"))
            #expect(try await test.end(of: job).counters.itemsDone == 10_604)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aFolderOfAPausedJobDoesNotHoldUpAnotherJob() async throws {
        let performer = FakePerformer(holds: true)
        let source = try await memory([TreeNode("a", .directory([small("x")]))])
        try await withQueue(runningItems: 1, sessions: FakeSessions([source]), performer: performer) { test in
            let first = try await test.queue.submit(copy("a"))
            await performer.started(1)
            performer.release(try #require(performer.now.starts.first).id)
            await performer.started(2)
            try await test.queue.pause(first)
            performer.releaseAll()
            try await test.items(of: first) { $0.map(\.item.state) == [.awaitingChildren, .done] }

            let second = try await test.queue.submit(copy("a"))
            #expect(try await test.end(of: second).state == .completed)
            try await test.queue.resume(first)
            #expect(try await test.end(of: first).state == .completed)
            #expect(await test.queue.isEmpty)
        }
    }

    // MARK: Errors

    @Test func aSourceThatCannotBeListedEndsItsKnownChildrenAndTheRestGoesOn() async throws {
        let performer = FakePerformer(holds: true)
        let bad = try Location.at("bad").path
        let source = HookedFileSystem(
            wrapped: try await memory(
                [
                    TreeNode("bad", .directory([small("x"), small("y")])),
                    TreeNode("good", .directory([small("g")])),
                ], listBatchSize: 1),
            beforeBatch: { path, number in
                if path == bad, number == 1 { throw VFSError.permissionDenied(path) }
            })
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("bad", "good"))
            // `bad` is held, so its child is still waiting.
            try await test.items(of: job) { $0.first?.item.state == .failed }
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completedWithErrors)
            let items = try await test.queue.items(of: job)
            #expect(items.filter { $0.item.state == .failed }.map(\.name) == ["bad", "x"])
            #expect(items.filter { $0.item.state == .done }.map(\.name) == ["good", "g"])
            #expect(items.allSatisfy { $0.item.lastError == ($0.item.state == .done ? nil : .permissionDenied(bad)) })
            #expect(!performer.now.starts.contains { $0.name == "x" })
        }
    }

    /// `x` is done, but its batch has not ended, so the journal does not know it yet.
    @Test func aSourceThatCannotBeListedKeepsWhatABatchHasDone() async throws {
        let performer = FakePerformer(holds: true)
        let fails = Watched(false)
        let bad = try Location.at("bad").path
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("bad", .directory([small("x"), small("y"), small("z")]))]),
            beforeBatch: { path, number in
                guard number == 1 else { return }
                await fails.wait { $0 }
                throw VFSError.permissionDenied(path)
            })
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("bad"))
            try await test.items(of: job) { $0.count == 4 }
            for count in 1...2 {
                await performer.started(count)
                performer.release(try #require(performer.now.starts.last).id)
            }
            await performer.started(3)
            #expect(try await test.queue.names(.running, of: job) == ["x", "y", "z"])
            fails.update { $0 = true }

            let end = try await test.end(of: job)
            #expect(end.state == .completedWithErrors)
            #expect(end.counters.itemsDone == 1)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.item.state) == [.failed, .done, .failed, .failed])
            #expect(
                items.map(\.item.lastError) == [
                    .permissionDenied(bad), nil, .permissionDenied(bad), .permissionDenied(bad),
                ])
            #expect(performer.now.starts.map(\.name) == ["bad", "x", "y"])
        }
    }

    @Test(
        arguments: [
            VFSError.connectionLost, VFSError.hostNotFound("host"), VFSError.cancelled, CancellationError(),
        ] as [any Error])
    func anErrorOfTheConnectionIsTriedAgainAfterASecond(error: any Error) async throws {
        let calls = Watched(0)
        let source = try await memory([small("x")])
        let sessions = FakeSessions([source]) { _ in
            calls.update { $0 += 1 }
            if calls.value == 1 { throw error }
        }
        try await withQueue(sessions: sessions) { test in
            let job = try await test.queue.submit(copy("x"))
            await test.time.waitForSleepers(1)
            test.time.advance(by: .milliseconds(999))
            // Still the same call.
            await test.time.waitForSleepers(1)
            #expect(calls.value == 1)
            #expect(try await test.queue.jobs().first?.state == .queued)

            test.time.advance(by: .milliseconds(1))
            #expect(try await test.end(of: job).state == .completed)
            #expect(calls.value == 2)
        }
    }

    @Test func anyOtherErrorEndsTheExpansion() async throws {
        let sessions = FakeSessions { _ in throw VFSError.protocolViolation(detail: "x") }
        try await withQueue(sessions: sessions) { test in
            let job = try await test.queue.submit(copy("x"))
            let end = try await test.end(of: job)
            #expect(end.state == .failed)
            #expect(end.counters.expansionComplete)
            #expect(end.counters.itemsTotal == 0)
            #expect(end.startedAt != nil && end.finishedAt != nil)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aJobWhoseExpansionEndedEarlyIsNotCompleted() async throws {
        let sessions = FakeSessions([try await memory([small("x")])]) {
            if $0 == far { throw VFSError.protocolViolation(detail: "x") }
        }
        try await withQueue(sessions: sessions) { test in
            let sources = [SourceRef(location: try .at("x")), SourceRef(location: try .at("y", on: far))]
            let job = try await test.queue.submit(
                JobSpec(operation: .copy(sources: sources, destinationDirectory: .at("in"))))
            #expect(try await test.end(of: job).state == .completedWithErrors)
            #expect(try await test.queue.names(.done, of: job) == ["x"])
        }
    }

    @Test func anUnknownErrorFailsTheDirectoriesThatAreLeftWithoutItsText() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let source = try await memory([TreeNode("a", .directory([small("x")])), TreeNode("b", .directory([]))])
        let sessions = FakeSessions([source]) { _ in
            // Both sources have been added.
            if try await queue.value?.jobs().first?.counters.itemsTotal == 2 { throw ForeignError() }
        }
        try await withQueue(sessions: sessions) { test in
            queue.update { $0 = test.queue }
            let job = try await test.queue.submit(copy("a", "b"))
            #expect(try await test.end(of: job).state == .failed)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.name) == ["a", "b"])
            for item in items {
                guard case .other(_, code: 0, message: "") = item.item.lastError else {
                    Issue.record("\(String(describing: item.item.lastError))")
                    continue
                }
                #expect(!"\(item)".contains("raw server text"))
            }
            #expect(try await test.queue.journal(hasListedAll: job))
        }
    }

    @Test func aSessionThatCannotBeOpenedIsAnAttemptOfTheFirstItemOfTheBatch() async throws {
        try await withQueue(runningItems: 1) { test in
            test.sessions.failOpening(of: further, with: VFSError.serverBusy())
            let job = try await test.queue.submit(spec(), items: files(3, from: far, to: further, size: 10))
            let items = try await test.items(of: job) { $0.map(\.item.state) == [.retryWait, .done, .done] }
            #expect(items[0].item.lastError == .serverBusy())
            #expect(items.map(\.attempts) == [1, 0, 0])
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.performer.now.starts.map(\.name) == ["f1", "f2", "f0"])
            // The session that was opened before the other one failed is closed.
            #expect(test.sessions.usage(of: far) == .init(open: 0, most: 1, total: 3))
        }
    }

    @Test(arguments: [CancellationError(), VFSError.cancelled] as [any Error])
    func aCancellationThatNobodyAskedForIsAFailure(error: any Error) async throws {
        try await withQueue(performer: FakePerformer { _ in throw error }) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: job).state == .failed)
            let item = try #require(try await test.queue.items(of: job).first).item
            #expect(item.state == .failed)
            #expect(item.lastError == .cancelled)
        }
    }

    /// Each backend reports a cancelled task in its own way.
    @Test(arguments: [CancellationError(), VFSError.cancelled, VFSError.connectionLost] as [any Error], [true, false])
    func aStopOutweighsTheErrorButNotTheResult(error: any Error, isConnected: Bool) {
        for stop in [RunControl.Stop.pause, .cancel] {
            func outcome(of error: (any Error)?, _ phase: ItemWork.Phase, isExpanded: Bool) -> JobItem.State {
                let outcome = TransferQueue.outcome(
                    of: error, stop: stop, phase: phase, isExpanded: isExpanded, isConnected: isConnected)
                #expect(outcome.error == nil)
                return outcome.state
            }
            #expect(outcome(of: error, .start, isExpanded: false) == .pending)
            #expect(outcome(of: error, .start, isExpanded: true) == .pending)
            #expect(outcome(of: error, .finish, isExpanded: true) == .awaitingChildren)
            #expect(outcome(of: nil, .start, isExpanded: false) == .done)
            #expect(outcome(of: nil, .start, isExpanded: true) == .awaitingChildren)
            #expect(outcome(of: nil, .finish, isExpanded: true) == .done)
        }
    }

    @Test(arguments: [
        (VFSError.connectionLost, true), (.timedOut, true), (.serverBusy(), true), (.connectionRefused, true),
        (.hostNotFound("host"), true), (.cancelled, false), (.readOnly, false),
        (.other(domain: "x", code: 1, message: ""), false),
    ])
    func anErrorOfALostConnectionIsNotAFailure(error: VFSError, waits: Bool) {
        let start = TransferQueue.outcome(of: error, stop: nil, phase: .start, isExpanded: false, isConnected: false)
        #expect(start.state == (waits ? .waitingForConnection : .failed))
        #expect(start.error == error)
        let finish = TransferQueue.outcome(of: error, stop: nil, phase: .finish, isExpanded: true, isConnected: false)
        #expect(finish.state == (waits ? .awaitingChildren : .failed))
        let connected = TransferQueue.outcome(
            of: error, stop: nil, phase: .start, isExpanded: false, isConnected: true)
        #expect(connected.state == (waits ? .retryWait : .failed) && connected.error == error)
        // Nobody would report the connection again, so an error of it counts here too.
        #expect(connected.isAttempt == waits)
        #expect(start.isAttempt == error.isRetryable && finish.isAttempt == error.isRetryable)
        let unopened = TransferQueue.outcome(
            of: error, stop: nil, phase: .start, isExpanded: false, isConnected: false, isPerformed: false)
        #expect(!unopened.isAttempt)
    }

    /// Of the password of the archive, not of the connection that the other side needs.
    @Test(arguments: [true, false])
    func aWrongPasswordOfAnArchiveIsAFailure(isConnected: Bool) {
        let error = VFSError.authenticationFailed(reason: "")
        let outcome = TransferQueue.outcome(
            of: error, stop: nil, phase: .start, isExpanded: false, isConnected: isConnected, isFromArchive: true)
        #expect(outcome.state == (isConnected ? .failed : .waitingForConnection))
        #expect(!outcome.isAttempt && outcome.error == error)
    }

    @Test func theBytesOfAnItemAreRecordedWhenItEnds() async throws {
        let performer = FakePerformer { work in
            work.control.bytesDone += 700
            if work.item.name == "f1" { throw VFSError.readOnly }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3, size: 1000))
            #expect(try await test.end(of: job).counters.bytesDone == 2100)
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.item.state) == [.done, .failed, .done])
            // Each item starts from its own count, not from that of the one before.
            #expect(items.map(\.item.bytesDone) == [700, 700, 700])
        }
    }

    @Test(arguments: [JobItem.Action.copy, .delete])
    func aDirectoryThatNeedsAListingIsRefused(action: JobItem.Action) async throws {
        try await withQueue { test in
            let directory = PlannedItem(kind: .directory, action: action, source: try .at("a"))
            await #expect(throws: VFSError.unsupported(operation: "submit")) {
                try await test.queue.submit(spec(), items: files(1) + [directory])
            }
            #expect(try await test.queue.jobs().isEmpty)
            #expect(test.writes.value == 0)
            #expect(test.performer.now.starts.isEmpty)
        }
    }

    // MARK: Ends

    @Test(arguments: [
        (0, 0, JobState.completed), (3, 0, .completed), (2, 1, .completedWithErrors), (0, 2, .failed),
    ])
    func aJobEndsAsItsItemsDid(done: Int, failed: Int, state: JobState) async throws {
        let performer = FakePerformer { if $0.item.name.hasPrefix("bad") { throw VFSError.readOnly } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(done, "good") + files(failed, "bad"))
            let end = try await test.end(of: job)
            #expect(end.state == state)
            #expect(end.counters.itemsDone == done)
            #expect(end.counters.itemsFailed == failed)
            #expect(end.startedAt != nil && end.finishedAt != nil)
            #expect(try await test.queue.jobs() == [end])
            #expect(test.changes.value.map(\.state) == (done + failed == 0 ? [state] : [.running, state]))
            #expect(await test.queue.isEmpty)
        }
    }

    // MARK: Journal first

    @Test func theJournalKnowsOfAnItemBeforeItIsPerformed() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let seen = Recorder<(ItemWork.Phase, JobItem.State?)>()
        let performer = FakePerformer { work in
            let items = try await queue.value?.items(of: work.item.item.jobID)
            seen.append((work.phase, items?.first { $0.item.id == work.item.item.id }?.item.state))
        }
        let source = try await memory([TreeNode("a", .directory([small("x"), small("y")]))])
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            queue.update { $0 = test.queue }
            try await test.end(of: test.queue.submit(copy("a")))
            #expect(seen.values.count == 4)
            #expect(seen.values.allSatisfy { $0.1 == ($0.0 == .start ? .running : .awaitingChildren) })
        }
    }

    @Test func aRefusedSubmitChangesNothing() async throws {
        try await withQueue { test in
            await test.queue.beforeEachWrite { throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.submit(spec(), items: files(1)) }
            #expect(try await test.queue.jobs().isEmpty)
            #expect(await test.queue.isEmpty)

            await test.queue.beforeEachWrite {}
            let job = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.jobs().map(\.queuePosition) == [1])
        }
    }

    @Test func aRefusedStartHaltsTheQueue() async throws {
        try await withQueue { test in
            let writes = Watched(0)
            await test.queue.beforeEachWrite {
                writes.update { $0 += 1 }
                if writes.value == 2 { throw diskFull }
            }
            let job = try await test.queue.submit(spec(), items: files(5))
            #expect(try await test.queue.items(of: job).map(\.item.state) == Array(repeating: .pending, count: 5))
            #expect(try await test.queue.jobs().map(\.state) == [.queued])

            // Before it looks at anything else, such as an item that it would refuse.
            let directory = PlannedItem(kind: .directory, action: .copy)
            await #expect(throws: diskFull) { try await test.queue.submit(spec(), items: [directory]) }
            await #expect(throws: diskFull) { try await test.queue.submit(spec(), items: files(1)) }
            #expect(writes.value == 2)
            #expect(test.performer.now.starts.isEmpty)
        }
    }

    @Test func aRefusedEndHaltsTheQueueAndStopsWhatRuns() async throws {
        let performer = FakePerformer(holds: true)
        let sessions = FakeSessions { _ in throw VFSError.connectionLost }
        try await withQueue(runningItems: 2, sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3))
            await performer.started(2)
            // Its lister sleeps until the next try.
            let listed = try await test.queue.submit(copy("x"))
            await test.time.waitForSleepers(1)
            await test.queue.beforeEachWrite { throw diskFull }

            let running = performer.now.starts.map(\.id).sorted()
            performer.release(running[0])
            await performer.cancelled(running[1])
            #expect(performer.now.cancelled[running[1]] == .some(.cancel))
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.running, .running, .pending])
            await #expect(throws: diskFull) { try await test.queue.submit(spec(), items: files(1)) }
            await test.queue.hasStopped()
            #expect(performer.now.starts.count == 2)
            #expect(try await test.queue.jobs().map(\.state) == [.running, .queued])
            #expect(try await test.queue.items(of: listed).isEmpty)
        }
    }

    @Test func aRefusedWriteOfTheListerHaltsTheQueue() async throws {
        let source = try await memory([small("x")])
        try await withQueue(sessions: FakeSessions([source])) { test in
            let writes = Watched(0)
            await test.queue.beforeEachWrite {
                writes.update { $0 += 1 }
                if writes.value == 2 { throw diskFull }
            }
            let job = try await test.queue.submit(copy("x"))
            await writes.wait { $0 == 2 }
            await test.queue.hasStopped()
            await #expect(throws: diskFull) { try await test.queue.submit(copy("x")) }
            #expect(writes.value == 2)
            #expect(try await test.queue.items(of: job).isEmpty)
        }
    }
}

extension TransferQueue {
    fileprivate func journal(hasListedAll job: JobID) throws -> Bool {
        try journal.pendingDirectories(of: job).isEmpty
    }

    /// Returns when no task of the queue is left.
    fileprivate func hasStopped() async {
        for run in runs { await run.task?.value }
        for record in active.values { await record.lister?.value }
    }
}
