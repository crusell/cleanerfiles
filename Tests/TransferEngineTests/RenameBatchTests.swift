import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private typealias Pairs = [(String, String)]

private func fileName(_ text: String) -> FileName { FileName(raw: Data(text.utf8)) }

private func renameBatch(_ pairs: Pairs, on id: FileSystemID = .local) throws -> JobSpec.Operation {
    .renameBatch(
        directory: try .at("from", on: id),
        renames: pairs.map { RenamePair(from: fileName($0.0), to: fileName($0.1)) })
}

private let sameTime = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

/// A folder `from` whose files have their first name as content, all of one length, and the same date: nothing but the
/// content tells them apart.
private func folder(
    _ names: [String], caseSensitive: Bool = true, id: FileSystemID = .local
) async throws -> InMemoryFileSystem {
    let memory = try await fromAndTo(id, capabilities { $0.caseSensitive = caseSensitive })
    for name in names { try await memory.put(Data(name.utf8), at: "from/\(name)", sameTime) }
    return memory
}

/// The content under each name. Names are compared by their bytes.
private func contents(_ memory: InMemoryFileSystem) async throws -> [Data: String] {
    var files: [Data: String] = [:]
    for entry in try await memory.entries(path("from")) {
        files[entry.name.raw] = String(
            decoding: try await memory.readAll(path("from").appending(entry.name)), as: UTF8.self)
    }
    return files
}

private func named(_ names: [(String, String)]) -> [Data: String] {
    Dictionary(uniqueKeysWithValues: names.map { (Data($0.0.utf8), $0.1) })
}

private func isTemporary(_ path: VFSPath) -> Bool {
    path.components.last?.display.hasPrefix(FileName.renamePrefix) == true
}

/// A swap, a cycle of three, an open chain and a plain rename.
private let mixed: Pairs = [
    ("a", "b"), ("p", "q"), ("b", "a"), ("c", "d"), ("1", "2"), ("d", "e"), ("2", "3"), ("e", "c"),
]

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RenameBatch: SchedulerFixtures {
    private func after(_ pairs: Pairs) -> [Data: String] { named(pairs.map { ($0.1, $0.0) }) }

    private func before(_ pairs: Pairs) -> [Data: String] { named(pairs.map { ($0.0, $0.0) }) }

    private func expectDone(_ ended: Ended, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(ended.job.state == .completed, sourceLocation: sourceLocation)
        #expect(
            ended.items.allSatisfy {
                $0.item.state == .done && $0.tempName == nil && $0.step == .none && $0.item.warnings == []
                    && $0.item.resultPath == nil && $0.item.wasServerSide
            }, sourceLocation: sourceLocation)
    }

    // MARK: Order

    private static let orders: [(pairs: Pairs, cycles: Int)] = [
        ([("a", "b"), ("b", "a")], 1),
        ([("a", "b"), ("b", "c"), ("c", "a")], 1),
        ([("1", "2"), ("2", "3"), ("3", "4")], 0),
        ([("3", "4"), ("2", "3"), ("1", "2")], 0),
        (mixed, 2),
        ((0..<200).map { ("\($0 + 1000)", "\(($0 + 1) % 200 + 1000)") }, 1),
    ]

    @Test(arguments: orders.indices)
    func aCycleTakesOneTemporaryNameAndAChainNone(_ index: Int) async throws {
        let (pairs, cycles) = Self.orders[index]
        let memory = try await folder(pairs.map(\.0))
        let recorded = RecordingFileSystem(memory)
        try await withDataPath(recorded) { test in expectDone(try await test.run(renameBatch(pairs))) }
        #expect(try await contents(memory) == after(pairs))
        let calls = recorded.calls(.rename)
        #expect(calls.allSatisfy { $0.overwrite == false })
        let temporary = calls.filter { isTemporary($0.paths[1]) }.compactMap { $0.paths[1].components.last?.display }
        #expect(temporary.count == cycles && Set(temporary).count == cycles)
        // Spelled out, because the name is stored on disk.
        #expect(temporary.allSatisfy { $0.wholeMatch(of: /\.cfm-rename-[0-9a-f]{8}-[0-9]+/) != nil })
        #expect(calls.count == pairs.count + cycles)
    }

    @Test func aTemporaryNameThatIsTakenIsNotUsed() async throws {
        let pairs: Pairs = [("a", "b"), ("b", "a")]
        let memory = try await folder(["a", "b"])
        let job = JobID()
        let digits = job.uuidString.prefix(8).lowercased()
        // The ids of a new journal begin with 1.
        try await memory.put(Data("foreign".utf8), at: "from/\(FileName.renamePrefix)\(digits)-1")
        try await withDataPath(memory) { test in
            try await test.queue.submit(JobSpec(operation: renameBatch(pairs)), id: job)
            expectDone(try await test.ended(job))
        }
        var expected = after(pairs)
        expected[Data("\(FileName.renamePrefix)\(digits)-1".utf8)] = "foreign"
        #expect(try await contents(memory) == expected)
    }

    // MARK: One name or two

    /// Three kinds of file system: one that changes the case at once, one that takes the file itself for an occupied name,
    /// and one to which both are different names.
    @Test(arguments: [(false, false), (false, true), (true, false)])
    func aChangeOfCaseIsDone(caseSensitive: Bool, refuses: Bool) async throws {
        let pairs: Pairs = [("name", "Name"), ("other", "OTHER")]
        let memory = try await folder(pairs.map(\.0), caseSensitive: caseSensitive)
        var recorded = RecordingFileSystem(memory)
        recorded.before = { call in
            guard refuses, call.operation == .rename, let from = call.paths[0].components.last,
                let to = call.paths[1].components.last, FoldedName(from) == FoldedName(to)
            else { return }
            throw VFSError.alreadyExists(call.paths[1])
        }
        try await withDataPath(recorded) { [recorded] test in
            expectDone(try await test.run(renameBatch(pairs)))
            #expect(recorded.calls(.rename).filter { isTemporary($0.paths[1]) }.count == (refuses ? 2 : 0))
        }
        #expect(try await contents(memory) == after(pairs))
    }

    /// The name is taken by another file that differs only in case: the file goes back.
    @Test func aChangeOfCaseNeverReplaces() async throws {
        let memory = try await folder(["name", "Name"])
        try await withDataPath(memory) { test in
            let ended = try await test.run(renameBatch([("name", "Name")]))
            #expect(ended.items.map(\.item.lastError) == [.alreadyExists(try path("from/Name"))])
            #expect(ended.items.map(\.step) == [.none] && ended.items.map(\.item.warnings) == [[]])
        }
        #expect(try await contents(memory) == named([("name", "name"), ("Name", "Name")]))
    }

    @Test func aChangeOfUnicodeFormIsDone() async throws {
        let pairs: Pairs = [("e\u{301}", "\u{E9}"), ("\u{F6}", "o\u{308}")]
        let memory = try await folder(pairs.map(\.0))
        try await withDataPath(memory) { test in expectDone(try await test.run(renameBatch(pairs))) }
        #expect(try await contents(memory) == after(pairs))
    }

    /// On such a file system, `b` has the name `B`.
    @Test func aCycleIsFoundWithoutRegardToCase() async throws {
        let pairs: Pairs = [("a", "B"), ("b", "A"), ("c", "D"), ("d", "e")]
        let memory = try await folder(pairs.map(\.0), caseSensitive: false)
        try await withDataPath(memory) { test in expectDone(try await test.run(renameBatch(pairs))) }
        #expect(try await contents(memory) == after(pairs))
    }

    /// Where case counts, the names of this cycle take turns as if they were one (`ClaimKey`).
    @Test(arguments: [1, 4])
    func aCycleCanHaveNamesThatDifferOnlyInCase(runningItems: Int) async throws {
        let pairs: Pairs = [("a", "b"), ("b", "B"), ("B", "a"), ("x", "X"), ("X", "x")]
        let memory = try await folder(pairs.map(\.0))
        try await withDataPath(memory, runningItems: runningItems) { test in
            expectDone(try await test.run(renameBatch(pairs)))
        }
        #expect(try await contents(memory) == after(pairs))
    }

    // MARK: Refused

    @Test(arguments: [("x", "x"), ("\u{E9}", "e\u{301}")])
    func twoEntriesThatWantOneNameAreRefused(_ first: String, _ second: String) async throws {
        let memory = try await folder(["a", "b", "c"])
        let refusal = VFSError.alreadyExists(try path("from").appending(fileName(second)))
        try await withDataPath(memory) { test in
            await #expect(throws: refusal) {
                try await test.queue.submit(
                    JobSpec(operation: renameBatch([("a", first), ("c", "d"), ("b", second)])))
            }
            let jobs = try await test.queue.jobs()
            #expect(jobs.isEmpty)
        }
        #expect(try await contents(memory) == named([("a", "a"), ("b", "b"), ("c", "c")]))
    }

    @Test(arguments: [false, true])
    func namesThatDifferOnlyInCaseAreRefusedWhereTheyAreOne(caseSensitive: Bool) async throws {
        let pairs: Pairs = [("a", "Name"), ("b", "name"), ("c", "d"), ("e", "f"), ("f", "e")]
        let memory = try await folder(pairs.map(\.0), caseSensitive: caseSensitive)
        let recorded = RecordingFileSystem(memory)
        try await withDataPath(recorded) { test in
            let ended = try await test.run(renameBatch(pairs))
            if caseSensitive { return expectDone(ended) }
            #expect(ended.job.state == .failed && ended.job.counters.itemsFailed == pairs.count)
            #expect(recorded.calls(.rename).isEmpty)
            #expect(ended.items.contains { $0.item.lastError == .newNamesCollide })
        }
        #expect(try await contents(memory) == (caseSensitive ? after(pairs) : before(pairs)))
    }

    // MARK: Failures in the middle

    /// Every rename is refused once. Retry then does what is left.
    @Test(arguments: 1...10)
    func afterAnyFailureNothingIsLostAndRetryDoesTheRest(number: Int) async throws {
        let memory = try await folder(mixed.map(\.0))
        let refused = VFSError.permissionDenied(.root)
        let faulty = FaultyFileSystem(memory, faults: [.failCall(.rename, number: number, with: refused)])
        try await withDataPath(faulty) { test in
            let ended = try await test.run(renameBatch(mixed))
            #expect(ended.job.state == .completedWithErrors)
            let found = try await contents(memory)
            #expect(Set(found.values) == Set(mixed.map(\.0)) && found.count == mixed.count)
            for item in ended.items {
                // An entry has the name that the journal says.
                let isDone = item.item.state == .done
                let old = item.name
                let name =
                    isDone
                    ? item.item.destination?.path.components.last
                    : item.tempName ?? item.item.source?.path.components.last
                #expect(found[try #require(name).raw] == old)
                #expect(isDone || item.item.state == .failed)
                #expect((item.step == .renamedToTemp) == (item.tempName != nil))
                #expect(item.item.warnings == (item.tempName == nil ? [] : [ItemWarning.keptTemporaryName]))
            }
            #expect(ended.items.contains { $0.item.lastError == refused })

            #expect(try await test.retry(ended.job.id).state == .completed)
            expectDone((try #require(try await test.queue.jobs().first), try await test.queue.items(of: ended.job.id)))
        }
        #expect(try await contents(memory) == after(mixed))
    }

    @Test func whatIsBehindAFailureInAChainIsBlocked() async throws {
        let memory = try await folder(["1", "2", "3", "4"])
        try await withDataPath(memory) { test in
            // Somebody has `4`.
            let ended = try await test.run(renameBatch([("1", "2"), ("2", "3"), ("3", "4")]))
            #expect(
                ended.items.map(\.item.lastError) == [
                    .blockedByEarlierFailure, .blockedByEarlierFailure, .alreadyExists(try path("from/4")),
                ])
            #expect(ended.job.state == .failed)
        }
        #expect(try await contents(memory) == named(["1", "2", "3", "4"].map { ($0, $0) }))
    }

    /// Somebody takes the free name of a cycle while the file is under its temporary name.
    @Test(arguments: ["a", "b"])
    func aFileThatAppearsIsNeverReplaced(at name: String) async throws {
        let memory = try await folder(["a", "b"])
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            // `a` is free after the first rename, and `b` after the second.
            let isNow = name == "a" ? isTemporary(call.paths[1]) : call.paths[0].components.last == fileName("b")
            if isNow { try await memory.put(Data("foreign".utf8), at: "from/\(name)") }
        }
        try await withDataPath(recorded) { test in
            let ended = try await test.run(renameBatch([("a", "b"), ("b", "a")]))
            #expect(ended.job.counters.itemsDone == (name == "a" ? 0 : 1))
            let parked = try #require(ended.items[0].tempName)
            #expect(ended.items[0].item.warnings == [ItemWarning.keptTemporaryName])
            var expected = named([(name, "foreign"), (name == "a" ? "b" : "a", "b")])
            expected[parked.raw] = "a"
            #expect(try await contents(memory) == expected)

            // Retry finds the file, when the name is free again.
            try await memory.remove(path("from/\(name)"))
            #expect(try await test.retry(ended.job.id).state == .completed)
        }
        #expect(try await contents(memory) == after([("a", "b"), ("b", "a")]))
    }

    /// Another job writes to the new name of a file that has a temporary name. The file must not be forgotten for that.
    @Test func anotherJobDoesNotMakeTheQueueForgetAFile() async throws {
        let memory = try await folder(["a", "b"])
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            if call.paths[0].components.last == fileName("b") {
                try await memory.put(Data("foreign".utf8), at: "from/b")
            }
        }
        try await memory.put(Data("copied".utf8), at: "to/b")
        try await withDataPath(recorded) { test in
            let job = try await test.run(renameBatch([("a", "b"), ("b", "a")])).job.id
            let copy = try await test.run(
                .copy(sources: [SourceRef(location: .at("to/b"))], destinationDirectory: .at("from")),
                policy: .overwrite)
            #expect(copy.job.state == .completed)
            #expect(try await test.queue.items(of: job)[0].step == .renamedToTemp)
            try await memory.remove(path("from/b"))
            #expect(try await test.retry(job).state == .completed)
        }
        #expect(try await contents(memory) == after([("a", "b"), ("b", "a")]))
    }

    // MARK: Lost answers and stops

    /// The answer to every rename is lost once, after it was done or instead of it.
    @Test(arguments: 1...10, [false, true])
    func aLostAnswerChangesNothing(number: Int, isDone: Bool) async throws {
        let memory = try await folder(mixed.map(\.0), id: far)
        let count = Watched(0)
        var recorded = RecordingFileSystem(memory)
        let lose: @Sendable (RecordingFileSystem.Call) async throws -> Void = { call in
            guard call.operation == .rename else { return }
            count.update { $0 += 1 }
            if count.value == number { throw VFSError.connectionLost }
        }
        if isDone { recorded.afterRename = lose } else { recorded.before = lose }
        try await withDataPath(recorded, runningItems: 1) { test in
            let job = try await test.queue.submit(JobSpec(operation: renameBatch(mixed, on: far)))
            try await test.items(of: job) { $0.contains { $0.item.state == .retryWait } }
            await test.passBackOff()
            expectDone(try await test.ended(job))
        }
        #expect(try await contents(memory) == after(mixed))
    }

    /// Wherever the user cancels, no file keeps a temporary name, and a cycle is done or as it was.
    @Test(arguments: 1...10, [false, true])
    func aCancelLeavesNoTemporaryName(number: Int, isAfter: Bool) async throws {
        let memory = try await folder(mixed.map(\.0))
        let count = Watched(0)
        let gate = Gate()
        var recorded = RecordingFileSystem(memory)
        let stop: @Sendable (RecordingFileSystem.Call) async throws -> Void = { call in
            guard call.operation == .rename else { return }
            count.update { $0 += 1 }
            if count.value == number { await gate.pass() }
        }
        if isAfter { recorded.afterRename = stop } else { recorded.before = stop }
        try await withDataPath(recorded, runningItems: 1) { test in
            let job = try await test.queue.submit(JobSpec(operation: renameBatch(mixed)))
            await gate.reached()
            try await test.queue.cancel(job)
            gate.open()
            let ended = try await test.ended(job)
            #expect(ended.job.state == .cancelled)
            #expect(ended.items.allSatisfy { $0.step == .none && $0.tempName == nil })
            // Undo goes by the state, so what was taken back must not count as done.
            let found = try await contents(memory)
            let done = ended.items.filter { $0.item.state == .done }
            for item in done { #expect(try found[#require(item.target?.path.components.last).raw] == item.name) }
            // `ended.job` is from before the clean-up, which can find that a cycle was completed.
            #expect(try #require(try await test.queue.jobs().first).counters.itemsDone == done.count)
        }
        let found = try await contents(memory)
        #expect(Set(found.values) == Set(mixed.map(\.0)) && found.count == mixed.count)
        let names = Dictionary(uniqueKeysWithValues: found.map { ($0.value, String(decoding: $0.key, as: UTF8.self)) })
        for (old, new) in mixed { #expect(names[old] == old || names[old] == new) }
        for cycle in [["a", "b"], ["c", "d", "e"]] {
            #expect(Set(cycle.map { names[$0] == $0 }).count == 1, "\(cycle) is half done")
        }
    }

    /// The server gives each file that it renames a new date, so nothing proves that `b` is the file of the cycle. It
    /// stays, and the file with the temporary name gets its new name.
    @Test func aCancelledCycleThatCannotGoBackGoesOn() async throws {
        let pairs: Pairs = [("a", "b"), ("b", "a")]
        let memory = try await folder(["a", "b"])
        let gate = Gate()
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            guard call.paths[0].components.last == fileName("b") else { return }
            let later = Timestamp(seconds: 1_600_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
            try await memory.put(Data("b".utf8), at: "from/a", later)
            await gate.pass()
        }
        try await withDataPath(recorded) { test in
            let job = try await test.queue.submit(JobSpec(operation: renameBatch(pairs)))
            await gate.reached()
            try await test.queue.cancel(job)
            gate.open()
            #expect(try await test.ended(job).items.allSatisfy { $0.step == .none })
        }
        #expect(try await contents(memory) == after(pairs))
    }

    /// `c` got a new date with its new name, so it stays there. It is done after all.
    @Test func whatCannotGoBackCountsAsDone() async throws {
        let pairs: Pairs = [("a", "b"), ("b", "c"), ("c", "a")]
        let memory = try await folder(["a", "b", "c"])
        let gate = Gate()
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            guard call.paths[0].components.last == fileName("c") else { return }
            let later = Timestamp(seconds: 1_600_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
            try await memory.put(Data("c".utf8), at: "from/a", later)
        }
        recorded.before = { call in
            if call.operation == .rename, call.paths[0].components.last == fileName("b") { await gate.pass() }
        }
        try await withDataPath(recorded) { test in
            let job = try await test.queue.submit(JobSpec(operation: renameBatch(pairs)))
            await gate.reached()
            try await test.queue.cancel(job)
            #expect(try await test.queue.items(of: job).allSatisfy { $0.item.state == .cancelled })
            gate.open()
            let ended = try await test.ended(job)
            #expect(ended.items.map(\.item.state) == [.cancelled, .cancelled, .done])
            #expect(ended.items[0].item.warnings == [ItemWarning.keptTemporaryName])
            let after = try #require(try await test.queue.jobs().first)
            #expect(after.counters.itemsDone == 1)
        }
    }

    /// Retry is under way with the last rename of the cycle when the user cancels, and that rename is done all the same.
    @Test func aCycleThatIsCompleteAfterACancelStaysDone() async throws {
        let pairs: Pairs = [("a", "b"), ("b", "a")]
        let memory = try await folder(["a", "b"])
        let (gate, once) = (Gate(), Once())
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            if call.paths[0].components.last == fileName("b") {
                try await memory.put(Data("foreign".utf8), at: "from/b")
            } else if !isTemporary(call.paths[1]), once.first() {
                await gate.pass()
            }
        }
        try await withDataPath(recorded) { test in
            let job = try await test.run(renameBatch(pairs)).job.id
            #expect(try await test.queue.items(of: job)[0].item.warnings == [ItemWarning.keptTemporaryName])
            try await memory.remove(path("from/b"))
            try await test.queue.retryFailed(job)
            await gate.reached()
            try await test.queue.cancel(job)
            gate.open()
            #expect(await test.queue.wait { $0.isEmpty })
            let items = try await test.queue.items(of: job)
            #expect(items.map(\.item.state) == [.cancelled, .done])
            #expect(items.allSatisfy { $0.step == .none && $0.item.warnings == [] })
            #expect(try #require(try await test.queue.jobs().first).counters.itemsDone == 1)
        }
        #expect(try await contents(memory) == after(pairs))
    }

    @Test func aFileThatCannotBeTakenBackIsReported() async throws {
        let memory = try await folder(["a", "b"])
        let gate = Gate()
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in if isTemporary(call.paths[1]) { await gate.pass() } }
        recorded.before = { call in
            if call.operation == .rename, isTemporary(call.paths[0]) { throw VFSError.permissionDenied(call.paths[0]) }
        }
        try await withDataPath(recorded) { test in
            let job = try await test.queue.submit(JobSpec(operation: renameBatch([("a", "b"), ("b", "a")])))
            await gate.reached()
            try await test.queue.cancel(job)
            gate.open()
            let parked = try await test.ended(job).items[0]
            #expect(parked.step == .renamedToTemp && parked.item.warnings == [ItemWarning.keptTemporaryName])
            let name = try #require(parked.tempName)
            #expect(try await contents(memory)[name.raw] == "a")
        }
    }

    /// The journal is about to forget the names of the file. It gets the free one of them. What is done stays done.
    @Test(arguments: ["a", "b"])
    func aRemovedJobLeavesNoTemporaryName(taken name: String) async throws {
        let memory = try await folder(["a", "b"])
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            let isNow = name == "a" ? isTemporary(call.paths[1]) : call.paths[0].components.last == fileName("b")
            if isNow { try await memory.put(Data("foreign".utf8), at: "from/\(name)") }
        }
        try await withDataPath(recorded) { test in
            let job = try await test.run(renameBatch([("a", "b"), ("b", "a")])).job.id
            #expect(try await test.queue.items(of: job)[0].tempName != nil)
            try await memory.remove(path("from/\(name)"))
            try await test.queue.removeJobs([job])
            #expect(try await test.queue.jobs().isEmpty)
        }
        #expect(
            try await contents(memory)
                == (name == "a" ? before([("a", "b"), ("b", "a")]) : after([("a", "b"), ("b", "a")])))
    }

    /// The connection is lost in the middle of a cycle, and the user cancels. The next engine puts the file back.
    @Test(arguments: [false, true])
    func aCancelWithoutAConnectionIsCleanedUpLater(restarts: Bool) async throws {
        let pairs: Pairs = [("a", "b"), ("b", "c"), ("c", "a")]
        let memory = try await folder(["a", "b", "c"], id: far)
        let sessions = Watched<FakeSessions?>(nil)
        var recorded = RecordingFileSystem(memory)
        // `a` has its temporary name and `c` the name `a`.
        recorded.before = { [far] call in
            guard call.operation == .rename, call.paths[0].components.last == fileName("b"), let now = sessions.value,
                now.status(of: far).isConnected, call.paths[1].components.last == fileName("c")
            else { return }
            now.setStatus(of: far, isConnected: false)
            throw VFSError.connectionLost
        }
        let pool = FakeSessions([recorded])
        sessions.update { $0 = pool }
        try await withQueues(
            restarts: restarts, endsAtRest: false, sessions: pool, itemPerformer: DataPath(),
            first: { test in
                let job = try await test.queue.submit(JobSpec(operation: renameBatch(pairs, on: far)))
                try await test.items(of: job) { $0.contains { $0.item.state == .waitingForConnection } }
                try await test.queue.cancel(job)
                let parked = try await test.queue.items(of: job)[0]
                #expect(parked.step == .renamedToTemp && parked.item.state == .cancelled)
                return job
            },
            second: { test, job in
                await test.setConnected(true, far)
                #expect(await test.queue.wait { $0.isEmpty })
                let items = try await test.queue.items(of: job)
                #expect(items.allSatisfy { $0.step == .none })
            })
        #expect(try await contents(memory) == before(pairs))
    }

    /// A pause in the middle keeps the place, also over an orderly end of the engine.
    @Test(arguments: [false, true])
    func aPausedCycleGoesOn(restarts: Bool) async throws {
        let pairs: Pairs = [("a", "b"), ("b", "c"), ("c", "a")]
        let memory = try await folder(["a", "b", "c"])
        let (gate, once) = (Gate(), Once())
        var recorded = RecordingFileSystem(memory)
        recorded.afterRename = { call in
            if isTemporary(call.paths[1]), once.first() { await gate.pass() }
        }
        try await withQueues(
            restarts: restarts, endsAtRest: false, sessions: FakeSessions([recorded]), itemPerformer: DataPath(),
            first: { test in
                let job = try await test.queue.submit(JobSpec(operation: renameBatch(pairs)))
                await gate.reached()
                try await test.queue.pause(job)
                gate.open()
                #expect(await test.queue.wait { $0.runs.isEmpty })
                return job
            },
            second: { test, job in
                try await test.queue.resume(job)
                expectDone(try await test.ended(job))
            })
        #expect(try await contents(memory) == after(pairs))
    }

    /// The time limit is what fails if the order takes more than linear time.
    @Test func aChainOfTenThousandIsPlannedInLinearTime() throws {
        let items = try (0..<10_000).map { index in
            runningItem(
                .rename, from: try .at("from/\(index)"), to: try .at("from/\((index + 1) % 10_000)"),
                id: JobItemID(index))
        }
        let plan = RenamePlan(items)
        #expect(plan.cycle(of: 0).count == 9_999)
        #expect(plan.cycle(of: 1).isEmpty)
        #expect(plan.waiters(of: 1) == [0])
    }
}
