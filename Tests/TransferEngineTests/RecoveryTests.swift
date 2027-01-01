import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let new = Node.file(Data("new content!".utf8))
/// As long as the new one, so that only its date and its content tell them apart.
private let old = Node.file(Data("old content!".utf8))
private let other = Node.file(Data("other".utf8))
private let link = Node.link("elsewhere")

private func steps(_ action: JobItem.Action, _ steps: TransferItem.Step...) -> Set<ActionStep> {
    Set(steps.map { ActionStep(action: action, step: $0) })
}

/// How the destination makes a file visible.
private enum Publishing: String, CaseIterable, Sendable {
    /// Under a temporary name first.
    case atomicRename, plainRename
    /// The sink publishes. The parts of an interrupted upload are kept, or not.
    case keepsParts, publishes

    var capabilities: Capabilities {
        TransferEngineTests.capabilities {
            $0.atomicRename = self != .plainRename
            $0.sinkPublishesAtomically = isBySink
            $0.resumeWrite = self != .publishes
        }
    }

    var isBySink: Bool { self == .keepsParts || self == .publishes }
}

/// What has the name at the destination already, and what becomes of it.
private enum Taken: String, CaseIterable, Sendable {
    case free, freeToKeepBoth, replaced, replacedOnAnswer, keptBoth

    var policy: ConflictPolicy {
        switch self {
        case .free, .replacedOnAnswer: .ask
        case .replaced: .overwrite
        case .keptBoth, .freeToKeepBoth: .keepBoth
        }
    }

    var isFree: Bool { self == .free || self == .freeToKeepBoth }
    var isReplaced: Bool { self == .replaced || self == .replacedOnAnswer }
}

private func operation(_ sources: [Spot], to folder: Spot, moves: Bool) throws -> JobSpec.Operation {
    let sources = try sources.map { SourceRef(location: try $0.location) }
    let folder = try folder.location
    return moves
        ? .move(sources: sources, destinationDirectory: folder)
        : .copy(sources: sources, destinationDirectory: folder)
}

// MARK: Scenarios

/// One file or link, from one file system to the other.
private func transfer(
    _ node: Node, _ publishing: Publishing, _ taken: Taken, moves: Bool, downloads: Bool = false,
    verification: VerificationLevel = .size, hidesSizes: Bool = false
) throws -> RecoveryScenario {
    let source: Spot = downloads ? .server("from/f") : .near("from/f")
    let side = downloads ? Spot.Side.near : .server
    let final = Spot(side: side, path: "to/f")
    let numbered = (2...3).map { Spot(side: side, path: "to/f \($0)") }
    let isFile = node == new
    let isBySink = isFile && publishing.isBySink

    var expected = steps(.copy, .none)
    if moves { expected.formUnion(steps(.copy, .copied)) }
    if taken.isReplaced, publishing == .plainRename {
        expected.formUnion(steps(.copy, .replacing))
    } else if isFile, moves || isBySink {
        expected.formUnion(steps(.copy, .published))
    }
    var scenario = RecoveryScenario(
        name: [
            moves ? "move" : "copy", isFile ? "file" : "link", downloads ? "down" : "up", publishing.rawValue,
            taken.rawValue, verification.rawValue,
        ].joined(separator: " ") + (hidesSizes ? " unknown size" : ""),
        tree: [source: node],
        spec: JobSpec(
            operation: try operation([source], to: Spot(side: side, path: "to"), moves: moves),
            conflictPolicy: taken.policy, verification: verification), steps: expected)
    // Without parts that are kept, or a file here, there is nothing to trust.
    scenario.hasPartialData = isFile && (downloads || publishing != .publishes)
    if downloads { scenario.near = publishing.capabilities } else { scenario.server = publishing.capabilities }
    scenario.hidesSizes = hidesSizes
    if isFile, publishing == .keepsParts { scenario.foreignUploads = [final] + numbered.prefix(1) }
    if !taken.isFree { scenario.tree[final] = old }
    if taken == .replacedOnAnswer { scenario.answers = [.fileExists: .replace] }
    scenario.watches = [
        Watch(
            source: moves ? source : nil, final: final, others: numbered, old: taken.isFree ? nil : old, new: node)
    ]
    // The exception of the roadmap: a moved link (D).
    if moves, !isFile, !taken.isReplaced {
        scenario.exceptions = [
            Exception(
                source: source, made: taken == .keptBoth ? numbered[0] : final,
                copy: numbered[taken == .keptBoth ? 1 : 0], asks: taken == .free)
        ]
    }
    return scenario
}

private func transfers(_ node: Node, moves: Bool) throws -> [RecoveryScenario] {
    var result: [RecoveryScenario] = []
    for taken in Taken.allCases {
        for publishing in Publishing.allCases {
            if node == link {
                // Such a sink cannot replace anything by a link. And it is made in the same way everywhere.
                if publishing.isBySink ? taken.isReplaced : publishing == .atomicRename && !taken.isReplaced {
                    continue
                }
                if publishing == .publishes { continue }
                result.append(try transfer(link, publishing, taken, moves: moves))
                continue
            }
            // How a name is chosen depends only on whether the sink publishes.
            if taken == .freeToKeepBoth, publishing == .atomicRename || publishing == .keepsParts { continue }
            result.append(try transfer(new, publishing, taken, moves: moves))
            if publishing == .keepsParts, taken == .free || taken == .replaced {
                result.append(try transfer(new, publishing, taken, moves: moves, hidesSizes: true))
            }
            if taken == .free, publishing.isBySink, !moves {
                // Whatever the job asks for, the journal says that the file is being published before it is there.
                result.append(try transfer(new, publishing, taken, moves: moves, verification: .none))
            }
            if taken == .free || taken == .replaced && !publishing.isBySink {
                // The journal does not say that an item is being verified.
                result.append(
                    try transfer(
                        new, publishing, taken, moves: moves,
                        verification: publishing == .plainRename ? .readBack : .checksum))
                if !publishing.isBySink {
                    result.append(try transfer(new, publishing, taken, moves: moves, downloads: true))
                }
            }
        }
    }
    return result
}

/// What has the name of a copied or moved folder.
private enum TakenFolder: String, CaseIterable, Sendable {
    case free, freeToKeepBoth, merged, replaced, keptBoth
}

private let folder: [String: Node] = [
    "d": .directory, "d/f": new, "d/l": link, "d/s": .directory, "d/s/g": other,
]

private func folderTransfer(_ taken: TakenFolder, _ publishing: Publishing, moves: Bool) throws -> RecoveryScenario {
    var expected = steps(.copy, .none, .madeFolder)
    if moves { expected.formUnion(steps(.copy, .copied)) }
    if moves || publishing.isBySink { expected.formUnion(steps(.copy, .published)) }
    var scenario = RecoveryScenario(
        name: "\(moves ? "move" : "copy") folder \(publishing.rawValue) \(taken.rawValue)",
        server: publishing.capabilities,
        spec: JobSpec(
            operation: try operation([.near("from/d")], to: .server("to"), moves: moves),
            conflictPolicy: taken == .keptBoth || taken == .freeToKeepBoth ? .keepBoth : .ask), steps: expected)
    for (path, node) in folder { scenario.tree[.near("from/" + path)] = node }
    switch taken {
    case .free, .freeToKeepBoth: break
    case .merged:
        scenario.tree.merge([.server("to/d"): .directory, .server("to/d/f"): old, .server("to/d/k"): old]) { $1 }
        scenario.answers = [.directoryExists: .merge, .fileExists: .replace]
        if publishing == .plainRename { scenario.steps.formUnion(steps(.copy, .replacing)) }
        if publishing == .keepsParts { scenario.foreignUploads = [.server("to/d/f")] }
    case .replaced:
        // It can be the destination seen on another way, so the lister looks.
        scenario.tree[.near("from/d/to")] = .directory
        scenario.tree.merge([
            .server("to/d"): .directory, .server("to/d/f"): old, .server("to/d/s"): .directory,
            .server("to/d/s/k"): old,
        ]) { $1 }
        scenario.answers = [.directoryExists: .replaceFolder]
    case .keptBoth: scenario.tree[.server("to/d")] = .directory
    }
    if moves {
        let made = (taken == .keptBoth ? "to/d 2" : "to/d") + "/l"
        scenario.exceptions = [
            Exception(
                source: .near("from/d/l"), made: .server(made), copy: .server(made + " 2"),
                asks: scenario.spec.conflictPolicy == .ask)
        ]
    }
    for path in ["d/f", "d/s/g"] {
        guard let node = folder[path] else { continue }
        // What Replace Folder removes is gone before the new one comes.
        let isKept = taken == .merged && path == "d/f"
        let numbered = taken == .keptBoth ? "to/d 2" + path.dropFirst() : "to/" + path
        scenario.watches.append(
            Watch(
                source: moves ? .near("from/" + path) : nil, final: .server(numbered),
                old: isKept || taken == .replaced && path == "d/f" ? old : nil, losesOld: taken == .replaced, new: node)
        )
    }
    return scenario
}

/// Within one file system.
private enum Rename: String, CaseIterable, Sendable {
    case free, replacedAtomically, replacedPlainly, replacedFolder, mergedFolder, keptBoth
}

private func renaming(_ node: Node, _ rename: Rename, copies: Bool) throws -> RecoveryScenario? {
    let isFolder = node == .directory
    var scenario = RecoveryScenario(
        name:
            "rename \(isFolder ? "folder" : node == new ? "file" : "link") \(rename.rawValue)\(copies ? " by copy" : "")",
        server: (rename == .replacedPlainly ? Publishing.plainRename : .atomicRename).capabilities,
        tree: [.server("from/f"): node],
        spec: JobSpec(operation: try operation([.server("from/f")], to: .server("to"), moves: true)),
        refusesRenameBetweenFolders: copies, steps: steps(.moveByRename, .none))
    if isFolder { scenario.tree[.server("from/f/g")] = other }
    let final = Spot.server("to/f")
    var previous: Node?
    switch rename {
    case .free: break
    case .replacedAtomically, .replacedPlainly:
        if isFolder { return nil }
        previous = old
        scenario.tree[final] = old
        scenario.spec.conflictPolicy = .overwrite
    case .replacedFolder:
        scenario.tree[final] = .directory
        scenario.tree[.server("to/f/k")] = old
        previous = .directory
        scenario.answers = isFolder ? [.directoryExists: .replaceFolder] : [.typeMismatch: .replace]
    case .mergedFolder:
        if !isFolder { return nil }
        scenario.tree[final] = .directory
        scenario.tree[.server("to/f/k")] = old
        scenario.answers = [.directoryExists: .merge]
    case .keptBoth:
        scenario.tree[final] = isFolder ? .directory : old
        previous = isFolder ? .directory : old
        scenario.spec.conflictPolicy = .keepBoth
    }
    scenario.hasPartialData = copies
    if rename == .mergedFolder {
        // The folder is not made, and each child is moved.
        scenario.steps.formUnion(steps(.copy, .none))
        scenario.steps.formUnion(copies ? steps(.moveByRename, .copied, .published) : [])
    } else if isFolder, copies {
        scenario.steps.formUnion(steps(.copy, .none, .madeFolder))
        scenario.steps.formUnion(steps(.copy, .copied, .published))
    } else if copies {
        scenario.steps.formUnion(steps(.moveByRename, .copied))
        if node == new, rename != .replacedPlainly {
            scenario.steps.formUnion(steps(.moveByRename, .published))
        }
    }
    if rename == .replacedPlainly { scenario.steps.formUnion(steps(.moveByRename, .replacing)) }
    if !isFolder {
        scenario.watches = [
            Watch(
                source: .server("from/f"), final: final, others: [.server("to/f 2"), .server("to/f 3")], old: previous,
                losesOld: rename == .replacedFolder, new: node)
        ]
        if copies, node == link, rename == .free || rename == .replacedFolder || rename == .keptBoth {
            let isNumbered = rename == .keptBoth
            scenario.exceptions = [
                Exception(
                    source: .server("from/f"), made: isNumbered ? .server("to/f 2") : final,
                    copy: .server(isNumbered ? "to/f 3" : "to/f 2"), asks: !isNumbered)
            ]
        }
    } else {
        let folder = rename == .keptBoth ? "to/f 2/g" : "to/f/g"
        scenario.watches = [Watch(source: .server("from/f/g"), final: .server(folder), new: other)]
    }
    return scenario
}

/// Within one server whose sinks publish. It copies to a free name itself, which gives the file that name at once, and it
/// cannot rename. A file that is replaced is streamed.
private func copyingWithin(_ publishing: Publishing, _ taken: Taken, moves: Bool) throws -> RecoveryScenario {
    let (source, final) = (Spot.server("from/f"), Spot.server("to/f"))
    let action = moves ? JobItem.Action.moveByRename : .copy
    var scenario = RecoveryScenario(
        name: "\(moves ? "move" : "copy") by the server \(publishing.rawValue) \(taken.rawValue)",
        server: publishing.capabilities, tree: [source: new],
        spec: JobSpec(
            operation: try operation([source], to: .server("to"), moves: moves), conflictPolicy: taken.policy),
        refusesRenameBetweenFolders: true, steps: steps(action, .none, .published))
    if moves { scenario.steps.formUnion(steps(action, .copied)) }
    if !taken.isFree { scenario.tree[final] = old }
    if publishing == .keepsParts { scenario.foreignUploads = [final] }
    scenario.watches = [
        Watch(
            source: moves ? source : nil, final: final, others: [.server("to/f 2"), .server("to/f 3")],
            old: taken.isFree ? nil : old, new: new)
    ]
    return scenario
}

/// The actions on single entries (transfers.md sections 6.6, 6.7 and 20.3).
private func singles() throws -> [RecoveryScenario] {
    let full: [Spot: Node] = [
        .near("from/f"): new, .near("from/l"): link, .near("from/d"): .directory, .near("from/d/g"): other,
        .near("from/d/s"): .directory, .near("from/d/s/h"): other,
    ]
    let targets = try ["from/f", "from/l", "from/d"].map { try Spot.near($0).location }
    var result: [RecoveryScenario] = []
    func add(
        _ name: String, _ operation: JobSpec.Operation, _ action: JobItem.Action, _ tree: [Spot: Node] = [:],
        _ change: (inout RecoveryScenario) -> Void = { _ in }
    ) {
        var scenario = RecoveryScenario(
            name: name, tree: tree, spec: JobSpec(operation: operation), steps: steps(action, .none),
            hasPartialData: false)
        change(&scenario)
        result.append(scenario)
    }
    add("delete", .delete(targets: targets), .delete, full)
    add("delete many at once", .delete(targets: targets), .delete, full) { $0.removesMany = true }
    add("trash", .trash(targets: targets), .trash, full)
    let names = ["f", "l", "d"].map {
        RenamePair(from: FileName(raw: Data($0.utf8)), to: FileName(raw: Data("new \($0)".utf8)))
    }
    add("batch rename", .renameBatch(directory: try Spot.near("from").location, renames: names), .rename, full)
    add("make directory", .makeDirectory(at: try Spot.near("to/d").location), .makeDirectory)
    for publishing in [Publishing.atomicRename, .keepsParts, .publishes] {
        add("create file \(publishing.rawValue)", .createFile(at: try Spot.server("to/f").location), .createFile) {
            $0.server = publishing.capabilities
            if publishing == .keepsParts { $0.foreignUploads = [.server("to/f")] }
        }
    }
    add(
        "create links",
        .createSymlink(links: try ["to/a", "to/b"].map { SymlinkSpec(at: try Spot.near($0).location, target: "x") }),
        .createSymlink)
    let changes = AttributeChanges(
        modified: Timestamp(seconds: 900_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true),
        permissions: 0o600)
    add("set attributes", .setAttributes(targets: [targets[0], targets[2]], changes: changes), .setAttributes, full)

    // All files of a batch look alike: the same size and date. Only the journal can tell which has been renamed.
    func rename(_ name: String, _ pairs: [(String, String)], parks: Bool = true, insensitive: Bool = false) throws {
        let pairs = pairs.map {
            RenamePair(from: FileName(raw: Data($0.0.utf8)), to: FileName(raw: Data($0.1.utf8)))
        }
        var tree: [Spot: Node] = [:]
        for (index, pair) in pairs.enumerated() {
            tree[.server("from/" + pair.from.display)] = .file(Data("content \(index % 10)".utf8))
        }
        add(name, .renameBatch(directory: try Spot.server("from").location, renames: pairs), .rename, tree) {
            if parks { $0.steps.formUnion(steps(.rename, .renamedToTemp)) }
            $0.server = capabilities { $0.caseSensitive = !insensitive }
        }
    }
    try rename("swap names", [("a", "b"), ("b", "a")])
    try rename("cycle and plain names", [("a", "b"), ("x", "y"), ("b", "c"), ("c", "a")])
    try rename("chain of names", [("1", "2"), ("2", "3"), ("3", "4")], parks: false)
    try rename("change of case", [("a", "A"), ("b", "B")], parks: false, insensitive: true)
    try rename("cycle without regard to case", [("a", "B"), ("b", "A")], insensitive: true)
    try rename("change of Unicode form", [("e\u{301}", "\u{E9}")])

    // A file under a temporary name that another engine gave it.
    let parked = FileName(raw: Data(".parked.cfmtemp".utf8))
    for isPlain in [false, true] {
        add(
            "parked file\(isPlain ? " without an atomic rename" : "")",
            .renameBatch(directory: try Spot.server("from").location, renames: [names[0]]), .rename,
            [.server("from/.parked.cfmtemp"): new]
        ) {
            $0.server = (isPlain ? Publishing.plainRename : .atomicRename).capabilities
            $0.steps.formUnion(steps(.rename, .renamedToTemp))
            guard let source = try? Spot.server("from/f").location, let final = try? Spot.server("from/new f").location
            else { return }
            $0.recorded = TransferItem(
                item: JobItem(
                    id: 1, jobID: recoveryJobID, kind: .file, action: .rename, source: source, destination: final,
                    size: 12,
                    bytesDone: 0, state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
                    wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil),
                tempName: parked, sourceSnapshot: Snapshot(size: 12, modified: recoveryDate, etag: nil),
                step: .renamedToTemp)
        }
    }
    return result
}

/// The policy `resume` goes on at the end of the file that has the name. A lost engine leaves it as it was or longer, and
/// the next one asks where it cannot tell.
private func continuing(_ publishing: Publishing, downloads: Bool) throws -> RecoveryScenario {
    let (source, folder): (Spot, Spot) = downloads ? (.server("from/f"), .near("to")) : (.near("from/f"), .server("to"))
    var scenario = RecoveryScenario(
        name: "continue file \(downloads ? "down" : "up") \(publishing.rawValue)",
        tree: [source: new, Spot(side: folder.side, path: "to/f"): .file(Data("new c".utf8))],
        spec: JobSpec(operation: try operation([source], to: folder, moves: false), conflictPolicy: .resume),
        answers: [.fileExists: .replace], steps: steps(.copy, .none, .continuing, .published))
    if downloads { scenario.near = publishing.capabilities } else { scenario.server = publishing.capabilities }
    return scenario
}

private func matrix() -> [RecoveryScenario] {
    do {
        var result = try singles()
        for publishing in [Publishing.atomicRename, .plainRename] {
            for downloads in [false, true] { result.append(try continuing(publishing, downloads: downloads)) }
        }
        for moves in [false, true] {
            result += try transfers(new, moves: moves) + transfers(link, moves: moves)
            for taken in TakenFolder.allCases {
                for publishing in [Publishing.plainRename, .keepsParts] {
                    result.append(try folderTransfer(taken, publishing, moves: moves))
                }
            }
            for taken in [Taken.free, .replaced, .keptBoth] {
                for publishing in [Publishing.keepsParts, .publishes] {
                    result.append(try copyingWithin(publishing, taken, moves: moves))
                }
            }
        }
        for node in [new, link, .directory] {
            for rename in Rename.allCases {
                for copies in [false, true] {
                    if let scenario = try renaming(node, rename, copies: copies) { result.append(scenario) }
                }
            }
        }
        return result
    } catch { preconditionFailure("\(error)") }
}

// MARK: Tests

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Recovery {
    private static let scenarios = matrix()

    @Test(arguments: scenarios)
    func anInterruptedJobIsDoneOnce(_ scenario: RecoveryScenario) async throws {
        let whole = try #require(try await run(scenario, [.max]))
        #expect(check(whole, whole, scenario) == [])
        let points = whole.losses[0].points
        var problems: [String] = []
        var met: Set<ActionStep> = []
        var (hasNamed, hasLeft) = (false, false)
        for hasRestarted in scenario.hasPartialData ? [false, true] : [false] {
            let seen = Seen()
            for number in points {
                guard let outcome = try await run(scenario, [number], hasRestarted, seen) else { continue }
                met.formUnion(outcome.losses[0].record.steps)
                if outcome.losses[0].record.uploads.contains(where: { $0 != nil }) { hasNamed = true }
                if !outcome.trees.uploads.isEmpty { hasLeft = true }
                problems += check(outcome, whole, scenario).map {
                    "\(number) \(outcome.losses[0].place ?? "-")\(hasRestarted ? " (Mac restarted)" : ""): \($0)"
                }
            }
        }
        // Where an upload is started, one engine is lost with its id in the journal.
        if hasNamed != whole.hasUploads { problems.append("an id was \(hasNamed ? "" : "not ")in the journal") }
        // With a known size, the upload is empty until its id is saved, and an empty one is not kept here.
        if hasLeft != scenario.hidesSizes {
            problems.append("an upload was \(hasLeft ? "" : "not ")left without an owner")
        }
        if met != scenario.steps { problems.append("steps: \(met) instead of \(scenario.steps)") }
        if !problems.isEmpty { Issue.record("\(points.count) points\n\(problems.joined(separator: "\n"))") }
    }

    /// So that a gap in the matrix shows.
    @Test func everyStepOfEveryActionIsMet() {
        let met = Set(Self.scenarios.flatMap(\.steps))
        let actions: [JobItem.Action] = [
            .copy, .moveByRename, .removeSource, .delete, .trash, .rename, .makeDirectory, .createFile, .createSymlink,
            .setAttributes,
        ]
        for action in actions {
            #expect(Set(met.filter { $0.action == action }.map(\.step)) == ActionStep.steps(of: action), "\(action)")
        }
    }

    /// The four places that a marker folder can be left in, and the lister's own marker in the first of them.
    @Test func everyMarkerThatIsLeftGoes() async throws {
        let item = FolderMarker.name(for: recoveryJobID, item: 1).display
        let lister = FolderMarker.name(for: recoveryJobID).display
        let scenarios = [
            try transfer(new, .plainRename, .keptBoth, moves: true),
            try folderTransfer(.replaced, .plainRename, moves: true),
            try #require(try renaming(new, .replacedFolder, copies: false)),
        ]
        var left: Set<String> = []
        for scenario in scenarios {
            let whole = try #require(try await run(scenario, [.max]))
            // All of them, also those where nothing has changed: calls that run side by side can change places between two
            // runs, and a marker may be there at one point only.
            for number in 0...(whole.losses[0].points.last ?? 0) {
                let outcome = try #require(try await run(scenario, [number]))
                left.formUnion(outcome.losses[0].trees.nodes.keys.map(\.path).filter { $0.hasSuffix(".cfmmark") })
                #expect(outcome.trees.temporaries == [], "cut off at \(number)")
            }
        }
        #expect(left == ["to/\(lister)", "to/\(item)", "from/\(item)", "to/d/\(item)", "to/f/\(item)"])
    }

    // MARK: More than one crash

    private static let twice: [RecoveryScenario] = {
        do {
            return [
                try transfer(new, .atomicRename, .free, moves: true),
                try transfer(link, .plainRename, .replaced, moves: true),
                try transfer(new, .plainRename, .replacedOnAnswer, moves: true, verification: .checksum),
                try transfer(new, .plainRename, .keptBoth, moves: true, downloads: true),
                try transfer(new, .keepsParts, .free, moves: false),
                try transfer(new, .keepsParts, .replaced, moves: true, hidesSizes: true),
                try copyingWithin(.publishes, .free, moves: true),
                try renaming(new, .replacedPlainly, copies: false),
                try folderTransfer(.replaced, .plainRename, moves: false),
            ].compactMap(\.self)
        } catch { preconditionFailure("\(error)") }
    }()

    /// The second engine is cut off at each of its points: before and after each write of its recovery, and in the work
    /// that follows.
    @Test(arguments: twice)
    func anEngineThatIsLostWhileItRecoversLosesNothing(_ scenario: RecoveryScenario) async throws {
        for hasRestarted in scenario.hasPartialData ? [false, true] : [false] {
            try await loseTwice(scenario, hasRestarted: hasRestarted)
        }
    }

    private func loseTwice(_ scenario: RecoveryScenario, hasRestarted: Bool) async throws {
        let whole = try #require(try await run(scenario, [.max]))
        let first = Seen()
        let second = Seen()
        // A folder has more items, whose points are much alike.
        let points = whole.losses[0].points
        try await withThrowingTaskGroup { group in
            for number in points where points.count < 30 || number % 5 == 0 {
                group.addTask {
                    guard let once = try await run(scenario, [number, .max], hasRestarted, first) else { return }
                    for next in once.losses[1].points {
                        guard let outcome = try await run(scenario, [number, next], hasRestarted, second)
                        else { continue }
                        let problems = check(outcome, whole, scenario)
                        #expect(problems == [], "cut off at \(number) and \(next), \(outcome.losses[1].place ?? "-")")
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// The mark of a power loss outlives an engine that quits in order before the item runs again (note of M2-T10).
    @Test func aPausedJobStartsFromZeroAfterAPowerLossAndAnOrderlyQuit() async throws {
        let content = Data("0123456789ab".utf8)
        let source = try await fromAndTo(.connection(UUID()))
        try await source.put(content, at: "from/file")
        let near = try await fromAndTo()
        let never = Watched(false)
        let hasPart = Watched(false)
        let destination = RecordingFileSystem(
            HookedFileSystem(
                wrapped: near,
                beforeWrite: { written in
                    guard written >= 8, !hasPart.value else { return }
                    hasPart.update { $0 = true }
                    // Ends with the engine.
                    await never.wait { $0 }
                    throw CancellationError()
                }))
        let sessions = FakeSessions([source, destination])
        try await withJournalDirectory { directory in
            func open(systemBootedAt: Date) async throws -> TestQueue {
                try await openQueue(
                    in: directory, sessions: sessions, itemPerformer: DataPath(chunkSize: 4),
                    resumesInterruptedTransfers: false, systemBootedAt: systemBootedAt)
            }
            let first = try await open(systemBootedAt: .distantPast)
            let job = try await first.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: try .at("from/file", on: source.id))],
                        destinationDirectory: .at("to"))))
            await hasPart.wait { $0 }
            await first.queue.loseEngine()
            #expect(try await near.content("to/.file.cfmpart") == content.prefix(8))
            try await near.put(Data(repeating: 0, count: 8), at: "to/.file.cfmpart")

            let second = try await open(systemBootedAt: .distantFuture)
            #expect(try await second.state(of: job) == .paused)
            try await second.queue.shutDown()
            await second.queue.loseEngine()

            let third = try await open(systemBootedAt: .distantPast)
            #expect(try await third.state(of: job) == .paused)
            try await third.queue.resume(job)
            #expect(try await third.end(of: job).state == .completed)
            await third.queue.loseEngine()
        }
        #expect(destination.options.map(\.mode) == [.create, .create])
        #expect(try await near.content("to/file") == content)
        #expect(try await near.names(in: "to") == ["file"])
    }

    // MARK: Helpers

    private func run(
        _ scenario: RecoveryScenario, _ cuts: [Int], _ hasRestarted: Bool = false,
        _ seen: Seen? = nil
    ) async throws -> RecoveryOutcome? {
        try await RecoveryTurns.shared.take()
        defer { Task { await RecoveryTurns.shared.giveBack() } }
        do {
            return try await withDeadline(.seconds(60)) {
                try await scenario.run(cuts: cuts, hasRestarted: hasRestarted, seen: seen)
            }
        } catch {
            Issue.record("cut off at \(cuts): \(error)")
            throw error
        }
    }

    /// The copy is complete and has its name, and the journal does not know it.
    private func isUndecided(_ exception: Exception, _ loss: RecoveryOutcome.Loss) -> Bool {
        guard let source = try? exception.source.location, let index = loss.record.sources.firstIndex(of: source)
        else { return false }
        let node = loss.trees.nodes[exception.source]
        return loss.record.steps[index].step == .none && node != nil && loss.trees.nodes[exception.made] == node
    }

    private func check(
        _ outcome: RecoveryOutcome, _ whole: RecoveryOutcome, _ scenario: RecoveryScenario
    ) -> [String] {
        var result = outcome.violations
        let job = outcome.job
        if job.state != .completed {
            result.append(
                "the job is \(job.state): \(outcome.items.map { "\($0.item.state) \($0.item.lastError.map { "\($0)" } ?? "")" })"
            )
        }
        let isOver = outcome.losses.last?.record.job.isTerminal == true
        if outcome.ends.count != (isOver ? 0 : 1) { result.append("\(outcome.ends.count) ends") }
        if job.counters != whole.job.counters { result.append("counters: \(job.counters)") }
        if outcome.items.count != whole.items.count { result.append("\(outcome.items.count) items") }
        let warnings = outcome.items.map(\.item.warnings)
        if warnings != whole.items.map(\.item.warnings) { result.append("warnings: \(warnings)") }

        // An engine was lost after an upload had begun and before the journal had its id: nobody can tell whose it is.
        let unnamed = outcome.losses.last { $0.record.uploads.contains(nil) }?.trees.uploads ?? [:]
        if outcome.trees.temporaries != Trees(uploads: unnamed).temporaries {
            result.append("left \(outcome.trees.temporaries)")
        }

        var expected = whole.trees
        expected.uploads = unnamed
        var questions: [Question] = []
        if let loss = outcome.losses.last {
            for exception in scenario.exceptions where isUndecided(exception, loss) {
                expected.nodes[exception.copy] = whole.trees.nodes[exception.made]
                expected.dates[exception.copy] = whole.trees.dates[exception.made]
                if exception.asks { questions.append(Question(kind: .fileExists, exception: exception.made)) }
            }
        }
        let asked = outcome.questions.filter { $0.exception != nil || scenario.answers[$0.kind] == nil }
        if asked != questions { result.append("asked \(asked) instead of \(questions)") }
        if let difference = outcome.trees.difference(from: expected) { result.append(difference) }
        return result
    }
}
