import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

// Conflict resolution end to end (transfers.md section 9): the real queue and `DataPath` on file systems in memory.
// What has to happen is written down here by hand, and not asked of `ConflictRules`.

/// Of the same size, so that a wrong file cannot pass by its size.
private let new = Data("new content".utf8)
private let old = Data("old content".utf8)
private let aside = Data("beside it".utf8)

private enum Kind: CaseIterable, Sendable {
    case file, link, folder
}

/// The date of the source beside that of what exists.
private enum Age: CaseIterable, Sendable {
    case newer, older, equal
}

private let precisions: [Timestamp.Precision] = [.nanosecond, .second, .minute, .day]
private let policies: [ConflictPolicy] = [.ask, .skip, .overwrite, .overwriteIfNewer, .keepBoth, .resume]

/// What one policy does with one pair of kinds.
private enum Cell: Sendable {
    case ask(ConflictKind)
    case skip, replace, keepBoth, merge
    /// Replaces a file only if the source is newer, and leaves it otherwise.
    case replaceIfNewer
    /// Merges, and does the same with each file that is on both sides.
    case mergeIfNewer
}

private let askFile = Cell.ask(.fileExists)
private let askFolder = Cell.ask(.directoryExists)
private let askType = Cell.ask(.typeMismatch)

private struct Row: Sendable {
    let source: Kind
    let existing: Kind
    /// In the order of `policies`.
    let cells: [Cell]

    init(_ source: Kind, _ existing: Kind, _ cells: Cell...) {
        self.source = source
        self.existing = existing
        self.cells = cells
    }
}

/// transfers.md sections 9.1, 9.2 and 9.4. `resume` asks like `ask`, because no file is smaller than its source.
private let table = [
    //  source   existing  ask        skip   overwrite  overwriteIfNewer  keepBoth   resume
    Row(.file, .file, askFile, .skip, .replace, .replaceIfNewer, .keepBoth, askFile),
    Row(.file, .link, askFile, .skip, .replace, .replaceIfNewer, .keepBoth, askFile),
    Row(.file, .folder, askType, .skip, askType, askType, .keepBoth, askType),
    Row(.link, .file, askFile, .skip, .replace, .replaceIfNewer, .keepBoth, askFile),
    Row(.link, .link, askFile, .skip, .replace, .replaceIfNewer, .keepBoth, askFile),
    Row(.link, .folder, askType, .skip, askType, askType, .keepBoth, askType),
    Row(.folder, .file, askType, .skip, askType, askType, .keepBoth, askType),
    Row(.folder, .link, askType, .skip, askType, askType, .keepBoth, askType),
    Row(.folder, .folder, askFolder, .skip, .merge, .mergeIfNewer, .keepBoth, askFolder),
]

/// What becomes of the item.
private enum Outcome: Equatable, Sendable {
    case asked(ConflictKind)
    case skipped, replaced, keptBoth, stopped
    /// `replacing`: the files that are on both sides, too.
    case merged(replacing: Bool)
}

private enum Route: CaseIterable, Sendable {
    case copy
    /// A move on one file system, with one rename that overwrites, and without.
    case moveAtOnce, moveByExchange
    case moveBetween

    var isMove: Bool { self != .copy }
    var isOneFileSystem: Bool { self == .moveAtOnce || self == .moveByExchange }
}

// MARK: Trees

/// `item` as each kind of source, by the path below the source folder.
private func incoming(_ kind: Kind) -> [String: Node] {
    switch kind {
    case .file: ["item": .file(new)]
    case .link: ["item": .link("beyond")]
    case .folder:
        [
            "item": .directory, "item/added": .file(new), "item/shared": .file(new), "item/sub": .directory,
            "item/sub/shared": .file(new),
        ]
    }
}

/// The destination folder with `item` as each kind. The link leads to `beside`, which shows whether it was followed.
private func present(_ kind: Kind) -> [String: Node] {
    let item: [String: Node] =
        switch kind {
        case .file: ["item": .file(old)]
        case .link: ["item": .link("beside")]
        case .folder:
            [
                "item": .directory, "item/kept": .file(old), "item/shared": .file(old), "item/sub": .directory,
                "item/sub/shared": .file(old),
            ]
        }
    return item.merging(["beside": .file(aside)]) { $1 }
}

/// What the destination folder holds in the end.
private func destinationTree(_ outcome: Outcome, _ source: Kind, _ existing: Kind) -> [String: Node] {
    var tree = present(existing)
    switch outcome {
    case .asked, .skipped, .stopped: break
    case .replaced:
        tree = tree.filter { !$0.key.hasPrefix("item/") }.merging(incoming(source)) { $1 }
    case .keptBoth:
        for (path, node) in incoming(source) { tree["item 2" + path.dropFirst("item".count)] = node }
    case .merged(let replacing):
        tree.merge(incoming(source)) { replacing ? $1 : $0 }
    }
    return tree
}

/// What the source folder holds in the end.
private func sourceTree(_ outcome: Outcome, _ source: Kind, _ route: Route) -> [String: Node] {
    let all = incoming(source)
    guard route.isMove else { return all }
    return switch outcome {
    case .asked, .skipped, .stopped: all
    case .replaced, .keptBoth, .merged(replacing: true): [:]
    case .merged(replacing: false): all.filter { $0.key != "item/added" }
    }
}

// MARK: File systems

/// The two folders of one job, with the dates that its conflicts are judged by.
private struct World {
    let route: Route
    let memoryFrom: InMemoryFileSystem
    let memoryTo: InMemoryFileSystem
    private let recordedFrom: RecordingFileSystem
    var to: RecordingFileSystem
    var from: RecordingFileSystem { route.isOneFileSystem ? to : recordedFrom }

    init(
        _ route: Route, _ source: Kind, _ existing: Kind, sourceDate: Timestamp, existingDate: Timestamp,
        trash: Bool = true
    ) async throws {
        self.route = route
        let capabilities = capabilities {
            $0.atomicRename = route != .moveByExchange
            $0.trash = trash
        }
        memoryFrom = InMemoryFileSystem(id: .local, capabilities: capabilities)
        memoryTo =
            route.isOneFileSystem
            ? memoryFrom : InMemoryFileSystem(id: Unit_Transfer_ConflictsPolicies().far, capabilities: capabilities)
        try await memoryFrom.make(under("from", incoming(source)))
        try await memoryTo.make(under("to", present(existing)))
        let date = { @Sendable (path: VFSPath) in
            path.components.first?.display == "from" ? sourceDate : existingDate
        }
        recordedFrom = dated(memoryFrom, date)
        to = dated(memoryTo, date)
    }

    var operation: JobSpec.Operation {
        get throws {
            let sources = [SourceRef(location: try .at("from/item"))]
            let directory = try Location.at("to", on: memoryTo.id)
            return route.isMove
                ? .move(sources: sources, destinationDirectory: directory)
                : .copy(sources: sources, destinationDirectory: directory)
        }
    }

    /// Everything on both file systems, so that no other name can be left anywhere: no temporary file and no marker.
    func expectTrees(
        source: [String: Node], destination: [String: Node], trashed: [String: Node] = [:], _ comment: Comment,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        var expected = under("to", destination)
        if !trashed.isEmpty { expected.merge(under(".Trash", trashed)) { $1 } }
        if route.isOneFileSystem {
            expected.merge(under("from", source)) { $1 }
        } else {
            #expect(try await memoryFrom.tree() == under("from", source), comment, sourceLocation: sourceLocation)
        }
        #expect(try await memoryTo.tree() == expected, comment, sourceLocation: sourceLocation)
    }

    /// The question about `item` as it is now.
    func question(_ kind: ConflictKind, of item: TransferItem) async throws -> Conflict {
        Conflict(
            jobID: item.item.jobID, itemID: item.item.id, kind: kind,
            source: try await from.stat(path("from/item"), followSymlinks: false),
            destination: try await to.stat(path("to/item"), followSymlinks: false), remaining: 0,
            sourceLocation: item.item.source, destinationLocation: item.target)
    }
}

/// The items of a job that has one source, `item`, after `outcome`.
private func expect(
    _ items: [TransferItem], _ outcome: Outcome, _ source: Kind, _ route: Route, _ comment: Comment,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let top = try #require(items.first { $0.parentItemID == nil }, comment, sourceLocation: sourceLocation)
    let state: JobItem.State =
        switch outcome {
        case .asked: .needsDecision
        case .skipped: .skipped
        case .stopped: .cancelled
        case .replaced, .keptBoth, .merged: .done
        }
    #expect(top.item.state == state, comment, sourceLocation: sourceLocation)
    let keptBoth = outcome == .keptBoth ? try path("to/item 2") : nil
    #expect(top.item.resultPath == keptBoth, comment, sourceLocation: sourceLocation)

    var below: [String: JobItem.State] = [:]
    var warned: [String: [String]] = [:]
    for item in items {
        let name = String(try #require(item.item.source).path.text.dropFirst("from/".count))
        if item.parentItemID != nil {
            below[name] = item.item.state
            #expect(item.item.resultPath == nil, comment, sourceLocation: sourceLocation)
        }
        if !item.item.warnings.isEmpty { warned[name] = item.item.warnings }
        #expect(item.tempName == nil, comment, sourceLocation: sourceLocation)
    }
    // A folder of a move that keeps a skipped child stays, and says so.
    let keepsChildren = outcome == .merged(replacing: false) && route.isMove
    let kept = [ItemWarning.sourceNotRemoved]
    #expect(
        warned == (keepsChildren ? ["item": kept, "item/sub": kept] : [:]), comment, sourceLocation: sourceLocation)

    let names = ["item/added", "item/shared", "item/sub", "item/sub/shared"]
    switch outcome {
    // What is below is listed or not, as far as the lister has come.
    case .asked: #expect(below.values.allSatisfy { $0 == .pending }, comment, sourceLocation: sourceLocation)
    case .skipped: #expect(below.values.allSatisfy { $0 == .skipped }, comment, sourceLocation: sourceLocation)
    case .stopped: #expect(below.values.allSatisfy { $0 == .cancelled }, comment, sourceLocation: sourceLocation)
    case .replaced, .keptBoth:
        // A folder that is moved by one rename has no items below it.
        let count = source == .folder && !route.isOneFileSystem ? names.count : 0
        #expect(below.count == count, comment, sourceLocation: sourceLocation)
        #expect(below.values.allSatisfy { $0 == .done }, comment, sourceLocation: sourceLocation)
    case .merged(let replacing):
        let shared: JobItem.State = replacing ? .done : .skipped
        #expect(
            below == ["item/added": .done, "item/shared": shared, "item/sub": .done, "item/sub/shared": shared],
            comment, sourceLocation: sourceLocation)
    }
}

// MARK: - The policies

private struct Case: Hashable, Sendable, CustomStringConvertible {
    let policy: ConflictPolicy
    let source: Kind
    let existing: Kind
    let age: Age
    let precision: Timestamp.Precision

    var description: String { "\(policy): \(source) onto \(existing), source \(age), to the \(precision)" }

    var outcome: Outcome {
        let row = table.first { $0.source == source && $0.existing == existing }!
        return switch row.cells[policies.firstIndex(of: policy)!] {
        case .ask(let kind): .asked(kind)
        case .skip: .skipped
        case .replace: .replaced
        case .keepBoth: .keptBoth
        case .merge: .merged(replacing: true)
        case .replaceIfNewer: age == .newer ? .replaced : .skipped
        case .mergeIfNewer: .merged(replacing: age == .newer)
        }
    }

    /// Of the source and of what exists. The differences are just inside and just outside the tolerance of the coarser
    /// precision, which is that of what exists (section 9.7).
    var dates: (source: Timestamp, existing: Timestamp) {
        let tolerance: Int64 =
            switch precision {
            case .nanosecond, .second: 2
            case .minute: 60
            case .day: 86_400
            }
        let difference =
            switch age {
            case .newer: tolerance + 1
            case .older: -tolerance - 1
            // Later, but not by enough.
            case .equal: tolerance
            }
        let then: Int64 = 1_700_000_000
        return (
            Timestamp(seconds: then + difference, nanoseconds: 0, precision: .nanosecond, zoneKnown: true),
            Timestamp(seconds: then, nanoseconds: 0, precision: precision, zoneKnown: true)
        )
    }

    static func all(precisions: [Timestamp.Precision]) -> [Case] {
        policies.flatMap { policy in
            table.flatMap { row in
                Age.allCases.flatMap { age in
                    precisions.map {
                        Case(policy: policy, source: row.source, existing: row.existing, age: age, precision: $0)
                    }
                }
            }
        }
    }
}

/// An answer to the question of one pair of kinds.
private struct Answer: Sendable {
    let source: Kind
    let existing: Kind
    let decision: ConflictDecision
    var age = Age.older
    let outcome: Outcome

    /// What is given up is moved to the Trash. A file that replaces a file is not.
    var removes: Bool { outcome == .replaced && (source == .folder || existing == .folder) }
}

/// Every decision that section 9.2 offers for each pair of kinds, and Replace if newer. Merge is asked about its
/// children, and has its own test.
private let answers: [Answer] = table.flatMap { row -> [Answer] in
    func answer(_ decision: ConflictDecision, _ outcome: Outcome, _ age: Age = .older) -> Answer {
        Answer(source: row.source, existing: row.existing, decision: decision, age: age, outcome: outcome)
    }
    let always = [answer(.skip, .skipped), answer(.keepBoth, .keptBoth), answer(.stop, .stopped)]
    guard case .ask(let kind) = row.cells[0] else { return [] }
    return switch kind {
    case .fileExists:
        always + [
            // Also onto a newer file.
            answer(.replace, .replaced), answer(.replaceIfNewer, .replaced, .newer),
            answer(.replaceIfNewer, .skipped, .older), answer(.replaceIfNewer, .skipped, .equal),
        ]
    case .directoryExists: always + [answer(.replaceFolder, .replaced)]
    default: always + [answer(.replace, .replaced)]
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsPolicies: SchedulerFixtures {
    /// Runs `body` for each value, a few at a time, and returns how many ran to their end.
    private func each<Value: Sendable & CustomStringConvertible>(
        _ values: [Value], _ body: @escaping @Sendable (Value) async throws -> Void
    ) async -> Int {
        await withTaskGroup(of: Bool.self) { group in
            var rest = values.makeIterator()
            var ran = 0
            var running = 0
            while true {
                while running < 8, let value = rest.next() {
                    running += 1
                    group.addTask {
                        do {
                            try await body(value)
                            return true
                        } catch {
                            Issue.record(error, "\(value.description)")
                            return false
                        }
                    }
                }
                guard let ended = await group.next() else { return ran }
                running -= 1
                if ended { ran += 1 }
            }
        }
    }

    /// Submits the job of `chosen` and looks at everything when it has ended or asks.
    private func run(_ chosen: Case, _ route: Route) async throws {
        let comment: Comment = "\(chosen.description), \(String(describing: route))"
        let dates = chosen.dates
        let world = try await World(
            route, chosen.source, chosen.existing, sourceDate: dates.source, existingDate: dates.existing)
        let outcome = chosen.outcome
        try await withDataPath(world.from, world.to) { test in
            let id = try await test.queue.submit(
                JobSpec(operation: try world.operation, conflictPolicy: chosen.policy))
            let items = try await test.settled(id)
            try expect(items, outcome, chosen.source, route, comment)

            if case .asked(let kind) = outcome {
                let top = try #require(items.first { $0.parentItemID == nil }, comment)
                #expect(test.conflicts.value == [try await world.question(kind, of: top)], comment)
                #expect(try await test.state(of: id)?.isTerminal == false, comment)
            } else {
                #expect(test.conflicts.value == [], comment)
                #expect(try await test.state(of: id) == .completed, comment)
            }
            try await world.expectTrees(
                source: sourceTree(outcome, chosen.source, route),
                destination: destinationTree(outcome, chosen.source, chosen.existing), comment)
        }
    }

    @Test func aCopyDoesWhatItsPolicySaysForEveryKindDateAndPrecision() async {
        let cases = Case.all(precisions: precisions)
        #expect(Set(cases).count == 648)
        #expect(await each(cases) { try await self.run($0, .copy) } == 648)
    }

    @Test(arguments: [Route.moveAtOnce, .moveByExchange, .moveBetween])
    private func aMoveDoesTheSameAndRemovesOnlyWhatIsDone(_ route: Route) async {
        let cases = Case.all(precisions: [.second])
        #expect(Set(cases).count == 162)
        #expect(await each(cases) { try await self.run($0, route) } == 162)
    }

    // MARK: - Answers

    /// Asks, answers with `answer`, and looks at everything.
    private func run(_ answer: Answer, _ route: Route, trash: Bool) async throws {
        let comment: Comment =
            "\(String(describing: answer)), \(String(describing: route)), trash: \(String(describing: trash))"
        let dates = Case(
            policy: .ask, source: answer.source, existing: answer.existing, age: answer.age, precision: .second
        ).dates
        let world = try await World(
            route, answer.source, answer.existing, sourceDate: dates.source, existingDate: dates.existing,
            trash: trash)
        try await withDataPath(world.from, world.to) { test in
            let id = try await test.queue.submit(JobSpec(operation: try world.operation))
            _ = try await test.settled(id)
            let question = try #require(try await test.conflicts(1).first, comment)
            try await test.answer(question, answer.decision)
            let items = answer.outcome == .stopped ? try await test.ended(id).items : try await test.settled(id)

            try expect(items, answer.outcome, answer.source, route, comment)
            #expect(test.conflicts.value.count == 1, comment)
            #expect(
                try await test.state(of: id) == (answer.outcome == .stopped ? .cancelled : .completed), comment)
            let givenUp = present(answer.existing).filter { $0.key != "beside" }
            try await world.expectTrees(
                source: sourceTree(answer.outcome, answer.source, route),
                destination: destinationTree(answer.outcome, answer.source, answer.existing),
                trashed: answer.removes && trash ? givenUp : [:], comment)
        }
    }

    @Test(
        arguments: [Route.copy, .moveAtOnce, .moveByExchange, .moveBetween], [true, false])
    private func eachDecisionGivesItsTree(_ route: Route, trash: Bool) async {
        // Four pairs of files and links with seven each, folder onto folder with four, four mismatches with four.
        #expect(answers.count == 48)
        await withTaskGroup(of: Void.self) { group in
            for answer in answers {
                group.addTask {
                    do { try await self.run(answer, route, trash: trash) } catch {
                        Issue.record(error, "\(String(describing: answer))")
                    }
                }
            }
        }
    }

    @Test(arguments: Route.allCases)
    private func aMergedFolderAsksForEachFileOnBothSides(_ route: Route) async throws {
        let date = Timestamp(seconds: 1_700_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        let world = try await World(route, .folder, .folder, sourceDate: date, existingDate: date)
        let comment: Comment = "\(String(describing: route))"
        try await withDataPath(world.from, world.to) { test in
            let id = try await test.queue.submit(JobSpec(operation: try world.operation))
            _ = try await test.settled(id)
            try await test.answer(try await test.conflicts(1)[0], .merge)

            // `sub` merges without a question.
            let questions = try await test.conflicts(3).dropFirst()
            #expect(questions.map(\.kind) == [.fileExists, .fileExists], comment)
            let items = try await test.settled(id)
            var byItem: [String: Conflict] = [:]
            for question in questions {
                let item = try #require(items.first { $0.item.id == question.itemID })
                byItem[try #require(item.item.source).path.text] = question
            }
            #expect(byItem.keys.sorted() == ["from/item/shared", "from/item/sub/shared"], comment)
            var merged = present(.folder)
            merged["item/added"] = .file(new)
            #expect(try await world.memoryTo.tree("to") == merged, comment)

            try await test.answer(try #require(byItem["from/item/shared"]), .replace)
            try await test.answer(try #require(byItem["from/item/sub/shared"]), .skip)
            let ended = try await test.ended(id)

            #expect(ended.job.state == .completed, comment)
            #expect(test.conflicts.value.count == 3, comment)
            merged["item/shared"] = .file(new)
            var left = incoming(.folder)
            if route.isMove {
                left["item/added"] = nil
                left["item/shared"] = nil
            }
            try await world.expectTrees(source: left, destination: merged, comment)
        }
    }

    // MARK: - A name that is taken late

    /// Calls `make` once, before the first call that would give `name` to something while nothing has it.
    private func appearing(
        _ name: String, in world: inout World, _ make: @escaping @Sendable (any FileSystem) async throws -> Void
    ) throws -> Watched<Bool> {
        let appeared = Watched(false)
        let target = try path("to/\(name)")
        let memory = world.memoryTo
        let naming: Set<FaultyFileSystem.Operation> = [.rename, .createDirectory, .createSymlink]
        world.to.before = { call in
            guard naming.contains(call.operation), call.paths.last == target,
                !appeared.value, try await memory.entryIfPresent(at: target) == nil
            else { return }
            appeared.update { $0 = true }
            try await make(memory)
        }
        return appeared
    }

    /// The name is free only after the old entry has gone, and something takes it before the incoming one does.
    @Test(
        arguments: [(Kind.folder, Kind.folder), (.file, .folder), (.link, .folder), (.folder, .file)],
        [Kind.file, .folder])
    private func whatAppearsAfterTheAnswerIsAskedAbout(_ pair: (Kind, Kind), late: Kind) async throws {
        let (source, existing) = pair
        let decision: ConflictDecision = source == .folder && existing == .folder ? .replaceFolder : .replace
        let kind: ConflictKind =
            switch (source, late) {
            case (.folder, .folder): .directoryExists
            case (.folder, _), (_, .folder): .typeMismatch
            default: .fileExists
            }
        let appeared: [String: Node] =
            late == .file
            ? ["item": .file(aside)] : ["item": .directory, "item/late": .file(aside)]
        let date = Timestamp(seconds: 1_700_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        for route in Route.allCases {
            let comment: Comment =
                "\(String(describing: source)) onto \(String(describing: existing)), \(String(describing: route))"
            var world = try await World(route, source, existing, sourceDate: date, existingDate: date)
            let hasAppeared = try appearing("item", in: &world) {
                try await $0.make(under("to", appeared).filter { $0.key != "to" })
            }
            let destination = appeared.merging(["beside": .file(aside)]) { $1 }
            let givenUp = present(existing).filter { $0.key != "beside" }
            try await withDataPath(world.from, world.to) { test in
                let id = try await test.queue.submit(JobSpec(operation: try world.operation))
                _ = try await test.settled(id)
                try await test.answer(try await test.conflicts(1)[0], decision)

                let question = try await test.conflicts(2)[1]
                let items = try await test.settled(id)
                #expect(hasAppeared.value, comment)
                #expect(question.kind == kind, comment)
                try expect(items, .asked(kind), source, route, comment)
                try await world.expectTrees(
                    source: incoming(source), destination: destination, trashed: givenUp, comment)

                try await test.answer(question, .skip)
                #expect(try await test.ended(id).job.state == .completed, comment)
                try await world.expectTrees(
                    source: incoming(source), destination: destination, trashed: givenUp, comment)
            }
        }
    }

    /// The decision is for the kind that was asked about.
    @Test(arguments: [(Kind.file, Kind.folder), (.folder, .file)])
    private func anotherKindThatHasTakenThePlaceIsAskedAbout(_ source: Kind, _ now: Kind) async throws {
        let decision: ConflictDecision = source == .file ? .replace : .merge
        let date = Timestamp(seconds: 1_700_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        for route in Route.allCases {
            let comment: Comment = "\(String(describing: source)), \(String(describing: route))"
            let world = try await World(route, source, source, sourceDate: date, existingDate: date)
            try await withDataPath(world.from, world.to) { test in
                let id = try await test.queue.submit(JobSpec(operation: try world.operation))
                _ = try await test.settled(id)
                let first = try await test.conflicts(1)[0]
                try await world.memoryTo.removeTree(path("to/item"))
                let taken = under("to", present(now)).filter { $0.key.hasPrefix("to/item") }
                try await world.memoryTo.make(taken)
                try await test.answer(first, decision)

                let question = try await test.conflicts(2)[1]
                let items = try await test.settled(id)
                #expect(question.kind == .typeMismatch, comment)
                try expect(items, .asked(.typeMismatch), source, route, comment)
                try await world.expectTrees(source: incoming(source), destination: present(now), comment)
            }
        }
    }

    @Test(arguments: [Kind.file, .link, .folder])
    private func aNumberedNameThatIsTakenLateIsNotReplaced(_ source: Kind) async throws {
        let date = Timestamp(seconds: 1_700_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        for route in Route.allCases {
            let comment: Comment = "\(String(describing: source)), \(String(describing: route))"
            var world = try await World(route, source, source, sourceDate: date, existingDate: date)
            let hasAppeared = try appearing("item 2", in: &world) { try await $0.put(aside, at: "to/item 2") }
            var destination = present(source)
            destination["item 2"] = .file(aside)
            for (name, node) in incoming(source) { destination["item 3" + name.dropFirst("item".count)] = node }
            try await withDataPath(world.from, world.to) { test in
                let ended = try await test.run(world.operation, policy: .keepBoth)

                #expect(hasAppeared.value, comment)
                #expect(ended.job.state == .completed, comment)
                #expect(
                    ended.items.first { $0.parentItemID == nil }?.item.resultPath == (try path("to/item 3")), comment)
                #expect(test.conflicts.value == [], comment)
                try await world.expectTrees(
                    source: route.isMove ? [:] : incoming(source), destination: destination, comment)
            }
        }
    }

    // MARK: - Unknown time zones

    /// The source is this many seconds later than what exists.
    private static let offsets: [(seconds: Int64, outcome: Outcome, warnings: [String])] = {
        let unclear = [ItemWarning.dateUnclear]
        let span: Int64 = 14 * 3600 + 2
        return [
            // Equal, which is decided before the zone is looked at.
            (0, .skipped, []), (2, .skipped, []), (-2, .skipped, []),
            (3, .skipped, unclear), (3600, .skipped, unclear), (14 * 3600, .skipped, unclear),
            (span, .skipped, unclear), (-3600, .skipped, unclear), (-span, .skipped, unclear),
            // More than a zone can make up.
            (span + 1, .replaced, []), (-span - 1, .skipped, []),
        ]
    }()

    @Test(arguments: [(false, true), (true, false), (false, false)], [ConflictPolicy.overwriteIfNewer, .ask])
    func anUnknownZoneMakesDifferencesUpToFourteenHoursUndetermined(
        _ zoneKnown: (source: Bool, existing: Bool), _ policy: ConflictPolicy
    ) async throws {
        let then: Int64 = 1_700_000_000
        for (seconds, outcome, warnings) in Self.offsets {
            for (source, route) in [Kind.file, .link].flatMap({ kind in Route.allCases.map { (kind, $0) } }) {
                let comment: Comment =
                    "\(String(describing: source)) \(String(seconds)) s later, \(String(describing: route))"
                let world = try await World(
                    route, source, .file,
                    sourceDate: Timestamp(
                        seconds: then + seconds, nanoseconds: 0, precision: .second, zoneKnown: zoneKnown.source),
                    existingDate: Timestamp(
                        seconds: then, nanoseconds: 0, precision: .second, zoneKnown: zoneKnown.existing))
                try await withDataPath(world.from, world.to) { test in
                    let id = try await test.queue.submit(
                        JobSpec(operation: try world.operation, conflictPolicy: policy))
                    var items = try await test.settled(id)
                    // The same when the user chooses Replace if newer.
                    if policy == .ask {
                        try await test.answer(try await test.conflicts(1)[0], .replaceIfNewer)
                        items = try await test.settled(id)
                    }
                    #expect(items.map(\.item.state) == [outcome == .replaced ? .done : .skipped], comment)
                    // Of the same size and an unclear date, the two can be one file: then the date stays behind.
                    let leavesDate = outcome == .replaced && source == .file && route == .moveBetween
                    let expected = leavesDate ? [ItemWarning.attributesDropped] : warnings
                    #expect(items.map(\.item.warnings) == [expected], comment)
                    #expect(try await test.ended(id).job.state == .completed, comment)
                    try await world.expectTrees(
                        source: sourceTree(outcome, source, route),
                        destination: destinationTree(outcome, source, .file), comment)
                }
            }
        }
    }

    @Test(arguments: Route.allCases)
    private func aMergeSkipsTheFilesWhoseDatesAreUnclear(_ route: Route) async throws {
        let then: Int64 = 1_700_000_000
        let world = try await World(
            route, .folder, .folder,
            sourceDate: Timestamp(seconds: then + 14 * 3600, nanoseconds: 0, precision: .second, zoneKnown: false),
            existingDate: Timestamp(seconds: then, nanoseconds: 0, precision: .second, zoneKnown: true))
        try await withDataPath(world.from, world.to) { test in
            let ended = try await test.run(world.operation, policy: .overwriteIfNewer)

            #expect(ended.job.state == .completed)
            let warnings = ended.items.reduce(into: [String: [String]]()) {
                $0[$1.item.source?.path.text ?? ""] = $1.item.warnings
            }
            let kept = route.isMove ? [ItemWarning.sourceNotRemoved] : []
            let unclear = [ItemWarning.dateUnclear]
            #expect(
                warnings == [
                    "from/item": kept, "from/item/added": [], "from/item/shared": unclear, "from/item/sub": kept,
                    "from/item/sub/shared": unclear,
                ])
            try await world.expectTrees(
                source: sourceTree(.merged(replacing: false), .folder, route),
                destination: destinationTree(.merged(replacing: false), .folder, .folder),
                "\(String(describing: route))")
        }
    }
}
