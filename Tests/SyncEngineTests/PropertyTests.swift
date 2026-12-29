import EngineProtocol
import Foundation
import SyncEngine
import Synchronization
import TestSupport
import Testing
import VFS

/// The properties of testing.md section 10 and one for the safety of deletions, each for many generated pairs of trees.
/// Everything follows from the seed, and the suite reads no clock.
///
/// By default the seeds are 0..<500. With `CFM_TEST_NIGHTLY=1` they are 20,000 from a random one, which is written to
/// standard error before the run. A failure names its seed; to repeat it, put it into `seeds`.
@Suite(.tags(.unit), .timeLimit(.minutes(60)))
struct Unit_Sync_Properties {
    private static func seeds(_ property: String) -> Range<UInt64> {
        guard ProcessInfo.processInfo.environment["CFM_TEST_NIGHTLY"] == "1" else { return 0..<500 }
        let first = UInt64.random(in: 0...(.max - 20_000))
        FileHandle.standardError.write(Data("Unit_Sync_Properties: \(property): first seed \(first)\n".utf8))
        return first..<first + 20_000
    }

    private func check(_ name: String, _ property: @escaping @Sendable (UInt64) async throws -> Void) async {
        await TreeBuilder.checkProperty(seeds: Self.seeds(name)) { seed, _ in
            try await property(seed)
            return true
        }
    }

    // MARK: - 1. After a one-way sync nothing is left to do

    @Test func oneWaySyncOfADerivedTreeLeavesEverythingIdentical() async {
        await check("derived one-way") { seed in
            var random = SeededGenerator(seed: seed)
            var options = Options(using: &random)
            options.mode = .oneWay
            let isToRight = options.direction == .leftToRight
            var generator = Generator(
                random: random, options: options, hasLinks: (isToRight ? options.right : options.left).symlinks)
            let source = generator.tree(depth: 0)
            let derived = generator.removingAndAging(source)
            let world = try await World(
                isToRight ? source : derived, isToRight ? derived : source, options: options, seed: seed)

            try await world.simulation.apply(try await world.compare().entries)

            let after = try await world.snapshots()
            for entry in try await world.compare().entries {
                try require(entry.action == .skip, "an action is left: \(describe(entry))")
                if world.sourceHasNoTime(entry, in: after) {
                    try require(
                        entry.difference == .differentUndetermined && entry.isConflict,
                        "a file without a time: \(describe(entry))")
                } else {
                    try require(entry.difference == .identical, "not identical: \(describe(entry))")
                }
            }
        }
    }

    @Test func oneWaySyncOfAnyPairLeavesNoActionAndWhatItDidIsIdentical() async {
        await check("any pair one-way") { seed in
            var random = SeededGenerator(seed: seed)
            var options = Options(using: &random)
            options.mode = .oneWay
            let world = try await World.pair(options, random, seed: seed)

            let done = try await world.compare().entries.filter { $0.action != .skip }
            try await world.simulation.apply(done)

            let targets = done.map { world.destinationNames($0) }
            let after = try await world.snapshots()
            var found: Set<[FileName]> = []
            for entry in try await world.compare().entries {
                try require(entry.action == .skip, "an action is left: \(describe(entry))")
                let names = world.destinationNames(entry)
                // Also what is in a folder that was copied, but for the links that the destination cannot hold.
                guard targets.contains(where: { names.starts(with: $0) }),
                    entry.reason != PlanReason.linksUnsupported.rawValue
                else { continue }
                found.insert(names)
                if world.sourceHasNoTime(entry, in: after) {
                    try require(
                        entry.difference == .differentUndetermined && entry.isConflict,
                        "a file without a time: \(describe(entry))")
                } else {
                    try require(entry.difference == .identical, "not identical after its action: \(describe(entry))")
                }
            }
            for (entry, names) in zip(done, targets) {
                try require(found.contains(names), "gone after its action: \(describe(entry))")
            }
        }
    }

    // MARK: - 2. Applying a plan twice

    @Test func applyingAPlanTwiceIsApplyingItOnce() async {
        await check("twice") { seed in
            var random = SeededGenerator(seed: seed)
            let options = Options(using: &random)
            let world = try await World.pair(options, random, seed: seed)

            let plan = try await world.compare()
            try await world.simulation.apply(plan.entries)
            let once = try await world.snapshots()
            try await world.simulation.apply(plan.entries)
            try require(try await world.snapshots() == once, "the second time changed something")

            let next = try await world.compare()
            for entry in next.entries where entry.action != .skip {
                // Decision 9a: without a time nothing says that the source has not changed, so Mirror copies again.
                try require(
                    options.mode == .mirror && entry.kind == .file
                        && entry.action == (options.direction == .leftToRight ? .copyToRight : .copyToLeft)
                        && entry.reason == PlanReason.orderUnclear.rawValue && world.sourceHasNoTime(entry, in: once),
                    "an action is left: \(describe(entry))")
            }
            try await world.simulation.apply(next.entries)
            try require(try await world.snapshots() == once, "copying again changed something")
        }
    }

    // MARK: - 3. Only inside the roots

    @Test func nothingOutsideTheRootsIsTouched() async {
        await check("roots") { seed in
            var random = SeededGenerator(seed: seed)
            let options = Options(using: &random)
            let world = try await World.pair(
                options, random, seed: seed, roots: (["base", "left"], ["other", "right"]))
            let before = try await world.snapshots()

            let plan = try await world.compare()
            for entry in plan.entries {
                try require(!entry.relativePath.isEmpty, "the root itself is an entry")
                for name in entry.relativePath + (entry.rightPath ?? []) {
                    try require(name.isPathComponent, "a name that leads out: \(describe(entry))")
                }
            }
            try await world.simulation.apply(plan.entries)

            let after = try await world.snapshots()
            for (old, new, root) in [
                (before.left, after.left, world.roots.left), (before.right, after.right, world.roots.right),
            ] {
                func outside(_ snapshot: Snapshot) -> Snapshot {
                    snapshot.filter { !($0.key.count > root.count && $0.key.starts(with: root)) }
                }
                try require(outside(old) == outside(new), "something outside the roots changed")
            }
        }
    }

    // MARK: - 4. A comparison changes nothing

    @Test func aComparisonWritesNothing() async {
        await check("dry run") { seed in
            var random = SeededGenerator(seed: seed)
            let options = Options(using: &random)
            let world = try await World.pair(options, random, seed: seed)
            let before = try await world.snapshots()
            for mode in [SyncSpec.Mode.oneWay, .twoWay, .mirror] {
                _ = try await world.compare(mode: mode)
            }
            try require(try await world.snapshots() == before, "a comparison changed a tree")
            let calls = world.left.changed.values + world.right.changed.values
            try require(calls.isEmpty, "a comparison called \(calls)")
        }
    }

    @Test func theRecorderSeesAWrite() async throws {
        var random = SeededGenerator(seed: 0)
        let options = Options(using: &random)
        let world = try await World([file("a")], [file("a"), file("b")], options: options, seed: 0)
        try await world.right.remove(path("b"))
        #expect(world.right.changed.values == ["remove"])
    }

    // MARK: - 5. Two-way

    @Test func twoWayCopiesOneChangeAndKeepsTwo() async {
        await check("two-way") { seed in try await twoWay(seed) }
    }

    /// What happened to one file since both sides were the same.
    private enum Change: CaseIterable {
        case none, left, right, addedLeft, addedRight, addedFolder
        case bothClear, bothAtOnce, bothWithoutTime, bothWithoutZone, bothWithinAMinute
    }

    private enum Outcome: Equatable {
        case unchanged, fromLeft, fromRight, conflict
    }

    private func twoWay(_ seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        var options = Options(using: &random)
        options.mode = .twoWay
        // Without both sides keeping times, a time says only when a file was written (transfers.md section 18.5).
        let keepsBoth = options.keepsTimes(options.left) && options.keepsTimes(options.right)

        var trees: [(left: [TreeNode], right: [TreeNode])] = [([], []), ([], [])]
        var expected: [[FileName]: Outcome] = [:]
        for folderIndex in 0..<2 {
            for index in 0..<Int.random(in: 1...6, using: &random) {
                let name = "f\(index)"
                let change = Change.allCases.randomElement(using: &random) ?? .none
                let base = noon + Int64.random(in: -100_000...0, using: &random)
                let later = base + Int64.random(in: 86_400...90_000, using: &random)
                let size = UInt64.random(in: 1...3, using: &random)
                func node(_ size: UInt64, _ content: UInt64, _ seconds: Int64, _ kind: TimeKind = .exact) -> TreeNode {
                    file(name, size: size, seed: content, kind.time(seconds))
                }
                // Either side can have no zone when the change is days apart anyway.
                let zone: TimeKind = Bool.random(using: &random) ? .exact : .noZone
                var (first, second): (TreeNode?, TreeNode?) = (node(size, 1, base), node(size, 1, base))
                var outcome = Outcome.unchanged
                switch change {
                case .none:
                    break
                case .left, .right:
                    // With the same size, only the time shows the change.
                    let newSize = Bool.random(using: &random) ? size : size + 1
                    let new = node(newSize, 2, later, zone)
                    if change == .left { first = new } else { second = new }
                    outcome = change == .left ? .fromLeft : .fromRight
                    // The known limit of transfers.md section 18.5: it is missed, and nothing is overwritten.
                    if newSize == size, !keepsBoth { outcome = .unchanged }
                case .addedLeft:
                    (second, outcome) = (nil, .fromLeft)
                case .addedRight:
                    (first, outcome) = (nil, .fromRight)
                case .addedFolder:
                    let added = folder(name, [node(size, 2, later), folder("in", [node(size, 3, base)])])
                    let isLeft = Bool.random(using: &random)
                    (first, second) = isLeft ? (added, nil) : (nil, added)
                    outcome = isLeft ? .fromLeft : .fromRight
                case .bothClear:
                    let leftWins = Bool.random(using: &random)
                    first = node(size + 1, 2, leftWins ? later + 90_000 : later, zone)
                    second = node(size + 2, 3, leftWins ? later : later + 90_000)
                    outcome = leftWins ? .fromLeft : .fromRight
                case .bothAtOnce:
                    first = node(size + 1, 2, later + Int64.random(in: 0...2, using: &random))
                    second = node(size + 2, 3, later)
                    outcome = .conflict
                case .bothWithoutTime:
                    first = node(size + 1, 2, later, .none)
                    second = node(size + 2, 3, later + Int64.random(in: -90_000...90_000, using: &random))
                    if Bool.random(using: &random) { swap(&first, &second) }
                    outcome = .conflict
                case .bothWithoutZone:
                    let apart = Int64.random(in: -14 * 3_600...14 * 3_600, using: &random)
                    first = node(size + 1, 2, later, .noZone)
                    second = node(size + 2, 3, later + apart)
                    if Bool.random(using: &random) { swap(&first, &second) }
                    outcome = .conflict
                case .bothWithinAMinute:
                    let apart = Int64.random(in: 3...59, using: &random)
                    let leftWins = Bool.random(using: &random)
                    first = node(size + 1, 2, leftWins ? later + apart : later)
                    second = node(size + 2, 3, leftWins ? later : later + apart)
                    // Seconds decide only when both times can be trusted.
                    outcome = !keepsBoth ? .conflict : leftWins ? .fromLeft : .fromRight
                }
                if let first { trees[folderIndex].left.append(first) }
                if let second { trees[folderIndex].right.append(second) }
                let names = (folderIndex == 0 ? [] : ["sub"]) + [name]
                expected[names.map { FileName(raw: Data($0.utf8)) }] = outcome
            }
        }
        let world = try await World(
            trees[0].left + [folder("sub", trees[1].left)], trees[0].right + [folder("sub", trees[1].right)],
            options: options, seed: seed)
        let before = try await world.snapshots()

        let plan = try await world.compare()
        try await world.simulation.apply(plan.entries)

        let after = try await world.snapshots()
        try require(before.left.keys.allSatisfy { after.left[$0] != nil }, "something was deleted on the left")
        try require(before.right.keys.allSatisfy { after.right[$0] != nil }, "something was deleted on the right")
        for (names, outcome) in expected {
            // With what is in it, if it is a folder.
            func part(_ snapshot: Snapshot) -> Snapshot { snapshot.filter { $0.key.starts(with: names) } }
            let (oldLeft, oldRight) = (part(before.left), part(before.right))
            let (newLeft, newRight) = (part(after.left), part(after.right))
            let held =
                switch outcome {
                case .unchanged, .conflict: newLeft == oldLeft && newRight == oldRight
                case .fromLeft: newLeft == oldLeft && newRight.mapValues(\.content) == oldLeft.mapValues(\.content)
                case .fromRight: newRight == oldRight && newLeft.mapValues(\.content) == oldRight.mapValues(\.content)
                }
            try require(held, "\(shown(names)): expected \(outcome)")
            if outcome == .conflict {
                let entry = plan.entries.first { $0.relativePath == names }
                try require(
                    entry?.isConflict == true && entry?.action == .skip, "\(shown(names)) is not reported as a conflict"
                )
            }
        }
    }

    // MARK: - 6. Identical trees

    @Test func identicalTreesGiveAnEmptyPlanWithEveryCapability() async {
        let covered = Mutex<Set<UInt64>>([])
        await check("identical") { seed in
            var random = SeededGenerator(seed: seed)
            var options = Options(using: &random)
            // The capabilities that the comparison looks at: case, the two ways to set a time, and links, on each side.
            let combination = seed % 256
            func capabilities(_ bits: UInt64) -> Capabilities {
                var capabilities = Capabilities.inMemoryDefault
                capabilities.caseSensitive = bits & 1 != 0
                capabilities.setModified = bits & 2 != 0
                capabilities.setModifiedOnWrite = bits & 4 != 0
                capabilities.symlinks = bits & 8 != 0
                return capabilities
            }
            options.left = capabilities(combination & 15)
            options.right = capabilities(combination >> 4)
            covered.withLock { _ = $0.insert(combination) }
            var generator = Generator(random: random, options: options)
            var tree = generator.tree(depth: 0)
            tree.append(TreeNode(name: otherEncoding, content: .file(size: 1, seed: 1), modified: time(noon)))
            let world = try await World(tree, tree, options: options, seed: seed)
            let before = try await world.snapshots()
            for mode in [SyncSpec.Mode.oneWay, .twoWay, .mirror] {
                for entry in try await world.compare(mode: mode).entries {
                    // Decision 9a: a pair without a time stays undetermined, and Mirror copies it.
                    if entry.difference == .differentUndetermined, world.sourceHasNoTime(entry, in: before) { continue }
                    try require(
                        entry.difference == .identical && entry.action == .skip && !entry.isConflict,
                        "\(mode): \(describe(entry))")
                }
            }
        }
        #expect(covered.withLock { $0.count } == 256)
    }

    // MARK: - 7. Safety

    @Test func nothingIsLost() async {
        await check("safety") { seed in
            var random = SeededGenerator(seed: seed)
            var options = Options(using: &random)
            let comparisons: [SyncSpec.Comparison] = [.sizeAndModified, .sizeAndModified, .sizeOnly, .checksum]
            options.compareBy = comparisons.randomElement(using: &random) ?? .sizeAndModified
            let world = try await World.pair(options, random, seed: seed)
            let before = try await world.snapshots()

            try await world.simulation.apply(try await world.compare().entries)

            let after = try await world.snapshots()
            let isToRight = options.direction == .leftToRight
            let sides = [
                (before.left, after.left, before.right, world.denied.left, world.protected.left, !isToRight),
                (before.right, after.right, before.left, world.denied.right, world.protected.right, isToRight),
            ]
            for (old, new, other, denied, protected, isDestination) in sides {
                if options.mode != .twoWay, !isDestination {
                    try require(old == new, "the source changed")
                }
                for names in new.keys where old[names] == nil {
                    try require(!names.contains(where: world.isExcluded), "an excluded entry appeared: \(shown(names))")
                }
                let partners = Dictionary(other.map { (textNames($0.key), $0.value) }) { first, _ in first }
                for (names, item) in old {
                    let isKept =
                        names.contains(where: world.isExcluded) || denied.contains(where: { names.starts(with: $0) })
                        || protected.contains(where: { names.starts(with: $0) })
                    if isKept {
                        try require(new[names] == item, "not left alone: \(shown(names))")
                        continue
                    }
                    guard let newItem = new[names] else {
                        try require(options.mode == .mirror && isDestination, "deleted: \(shown(names))")
                        try require(partners[textNames(names)] == nil, "deleted, the source has it: \(shown(names))")
                        continue
                    }
                    guard newItem != item, options.mode != .mirror else { continue }
                    try require(item.kind == .file && newItem.kind == .file, "replaced: \(shown(names))")
                    guard let partner = partners[textNames(names)], partner.content == newItem.content else {
                        throw Failure("replaced by something else than its partner: \(shown(names))")
                    }
                    try require(
                        options.isClearlyNewer(partner.modified, than: item.modified),
                        "replaced by a file that is not clearly newer: \(shown(names))")
                }
            }
        }
    }

    // MARK: - What the simulation refuses

    /// For `M4-T03`: a user's override must not delete what holds excluded items, or a name that could be the source's
    /// own.
    @Test func theSimulationRefusesAnOverriddenDeletion() async throws {
        var random = SeededGenerator(seed: 0)
        var options = Options(using: &random)
        (options.mode, options.direction, options.includeHidden) = (.mirror, .leftToRight, true)
        let twin = TreeNode(name: otherEncoding, content: .file(size: 1, seed: 1), modified: time(noon))
        let world = try await World(
            [file("t\u{E9}")], [folder("kept", [file(".DS_Store")]), twin], options: options, seed: 0)
        let before = try await world.snapshots()
        var entries = try await world.compare().entries.filter { $0.action == .skip }
        #expect(Set(entries.map(\.reason)) == ["containsExcluded", "nameEncoding"])
        for index in entries.indices { entries[index].action = .deleteRight }
        for entry in entries {
            await withKnownIssue { try await world.simulation.apply([entry]) }
        }
        #expect(try await world.snapshots() == before)
    }
}

// MARK: - Failures

private struct Failure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw Failure(message()) }
}

private func textNames(_ names: [FileName]) -> [String] {
    names.map { String(validating: $0.raw, as: UTF8.self) ?? "bytes " + $0.raw.base64EncodedString() }
}

private func shown(_ names: [FileName]) -> String { textNames(names).joined(separator: "/") }

private func describe(_ entry: SyncPlanEntry) -> String {
    "\(shown(entry.relativePath)): \(entry.difference) \(entry.action) \(entry.reason)"
}

// MARK: - Times

/// What a listing says about a time. The store holds none without a time or without a zone, so the nanoseconds of the
/// stored time say which one `World` shows.
private enum TimeKind: Int32 {
    case exact = 0
    case none = 1
    case noZone = 2

    func time(_ seconds: Int64) -> Timestamp {
        Timestamp(seconds: seconds, nanoseconds: rawValue, precision: .second, zoneKnown: true)
    }

    static func listed(_ entry: Entry) -> Entry {
        guard entry.kind == .file, let stored = entry.modified, let kind = TimeKind(rawValue: stored.nanoseconds),
            kind != .exact
        else { return entry }
        let shown =
            kind == .none
            ? nil : Timestamp(seconds: stored.seconds, nanoseconds: 0, precision: .second, zoneKnown: false)
        return Entry(
            name: entry.name, kind: entry.kind, size: entry.size, modified: shown, isHidden: entry.isHidden,
            backendSpecific: [:])
    }
}

/// A whole UTC midnight, more than three days after every generated time.
private let uploadTime = Timestamp(
    seconds: (noon / 86_400 + 10) * 86_400, nanoseconds: 0, precision: .second, zoneKnown: true)

// MARK: - Options

private struct Options: Sendable {
    var mode: SyncSpec.Mode
    var direction: SyncSpec.Direction
    var compareBy = SyncSpec.Comparison.sizeAndModified
    var left: Capabilities
    var right: Capabilities
    var includeHidden: Bool
    var preserveModified: Bool

    init(using random: inout SeededGenerator) {
        mode = [.oneWay, .twoWay, .mirror].randomElement(using: &random) ?? .oneWay
        direction = Bool.random(using: &random) ? .leftToRight : .rightToLeft
        func capabilities(using random: inout SeededGenerator) -> Capabilities {
            var capabilities = Capabilities.inMemoryDefault
            capabilities.caseSensitive = Bool.random(using: &random)
            // One side in four cannot set times at all, and three in four have links.
            let times = Int.random(in: 0..<4, using: &random)
            capabilities.setModified = times & 1 != 0
            capabilities.setModifiedOnWrite = times & 2 != 0
            capabilities.symlinks = Int.random(in: 0..<4, using: &random) != 0
            return capabilities
        }
        left = capabilities(using: &random)
        right = capabilities(using: &random)
        includeHidden = Bool.random(using: &random)
        preserveModified = Int.random(in: 0..<4, using: &random) != 0
    }

    func keepsTimes(_ side: Capabilities) -> Bool {
        preserveModified && (side.setModified || side.setModifiedOnWrite)
    }

    /// Whether the stored time `source` is beyond doubt later than `other`, judged without the rules under test.
    func isClearlyNewer(_ source: Timestamp?, than other: Timestamp?) -> Bool {
        guard let source, let other else { return false }
        let kinds = [source, other].map { TimeKind(rawValue: $0.nanoseconds) }
        if kinds.contains(TimeKind.none) { return false }
        var least: Int64 = kinds.contains(.noZone) ? 14 * 3_600 + 3 : 3
        if mode == .twoWay, !(keepsTimes(left) && keepsTimes(right)) { least = max(least, 60) }
        return source.seconds - other.seconds >= least
    }
}

// MARK: - Generator

/// Names that the exclusions of the specification leave out, and the patterns for those that are not fixed.
private let excludedNames = ["x.tmp", "X.TMP", ".git", "node_modules", ".DS_Store", ".cfm-y"]
private let patterns = ["*.tmp", ".git", "node_modules", ".DS_Store"]
/// No two of them are the same without case or Unicode form, so only what is added on purpose can collide.
private let ordinaryNames = ["a", "b", "c", "d", "e", "g", "n\u{F6}rd", ".hidden"]
/// Not UTF-8; its twin in UTF-8 is `t\u{E9}`.
private let otherEncoding = FileName(raw: Data([0x74, 0xE9]))

private func name(_ text: String) -> FileName { FileName(raw: Data(text.utf8)) }

/// Pairs of related trees. Colliding names are only put into folders that both sides have: what a copy of a folder that
/// holds them does is left to `M4-T03`.
private struct Generator {
    var random: SeededGenerator
    let options: Options
    var hasLinks = true
    /// Below the roots: the folders that cannot be read, and the items that no plan may touch.
    var denied: (left: [[FileName]], right: [[FileName]]) = ([], [])
    var protected: (left: [[FileName]], right: [[FileName]]) = ([], [])

    mutating func chance(_ oneIn: Int) -> Bool { Int.random(in: 0..<oneIn, using: &random) == 0 }

    private mutating func names(depth: Int) -> [String] {
        let count = Int.random(in: (depth == 0 ? 1 : 0)...(depth == 0 ? 5 : 3), using: &random)
        var names = ordinaryNames + (chance(2) ? excludedNames : [])
        names.shuffle(using: &random)
        return Array(names.prefix(count))
    }

    private mutating func time() -> Timestamp {
        let kind: TimeKind =
            switch Int.random(in: 0..<10, using: &random) {
            case 0: .none
            case 1, 2: .noZone
            default: .exact
            }
        return kind.time(noon + Int64.random(in: -172_800...172_800, using: &random))
    }

    private mutating func someFile(_ name: String) -> TreeNode {
        let size = UInt64.random(in: 0...3, using: &random)
        let content = UInt64.random(in: 1...3, using: &random)
        return TreeNode(name, .file(size: size, seed: content), modified: time())
    }

    /// Some of the targets lead out of the roots.
    private mutating func someLink(_ name: String) -> TreeNode {
        let targets = ["a", "../b", "../../beside", "/base/beside"]
        return link(name, to: targets.randomElement(using: &random) ?? "a")
    }

    private mutating func node(_ name: String, depth: Int) -> TreeNode {
        if depth < 2, chance(4) { return folder(name, tree(depth: depth + 1)) }
        if hasLinks, chance(8) { return someLink(name) }
        return someFile(name)
    }

    mutating func tree(depth: Int) -> [TreeNode] {
        names(depth: depth).map { node($0, depth: depth) }
    }

    /// The tree without some items, and with older files.
    mutating func removingAndAging(_ nodes: [TreeNode]) -> [TreeNode] {
        var result: [TreeNode] = []
        for var node in nodes {
            if chance(4) { continue }
            if case .directory(let children) = node.content { node.content = .directory(removingAndAging(children)) }
            if let modified = node.modified {
                // More than 14 hours, so that no time zone explains the distance.
                let kind = TimeKind(rawValue: modified.nanoseconds) ?? .exact
                let older = modified.seconds - Int64.random(in: 86_400...172_800, using: &random)
                node.modified = (kind == .none ? .exact : kind).time(older)
            }
            result.append(node)
        }
        return result
    }

    /// The same file, or one that differs in its time, its size or only its content.
    private mutating func changed(_ file: TreeNode) -> TreeNode {
        guard case .file(let size, let content) = file.content, let modified = file.modified else { return file }
        var other = file
        switch Int.random(in: 0..<4, using: &random) {
        case 0: other.modified = time()
        case 1: other.content = .file(size: size + 1, seed: content)
        case 2: other.content = .file(size: size, seed: content + 1)
        default: break
        }
        if other.modified == file.modified, !chance(3) {
            let shifts: [Int64] = [1, 2, 30, 59, 61, 1_800, 3_600, 5_000, 50_400, 86_400]
            let shift = (shifts.randomElement(using: &random) ?? 1) * (chance(2) ? 1 : -1)
            other.modified = TimeKind(rawValue: modified.nanoseconds)?.time(modified.seconds + shift)
        }
        return other
    }

    /// The trees of a folder that both sides have, below the names `parent`.
    mutating func pair(at parent: [FileName] = [], depth: Int = 0) -> (left: [TreeNode], right: [TreeNode]) {
        var left: [TreeNode] = []
        var right: [TreeNode] = []
        for text in names(depth: depth) {
            switch Int.random(in: 0..<8, using: &random) {
            case 0: left.append(node(text, depth: depth))
            case 1: right.append(node(text, depth: depth))
            case 2:
                let same = node(text, depth: depth)
                left.append(same)
                right.append(same)
            case 3:
                // Often of another type.
                left.append(node(text, depth: depth))
                right.append(node(text, depth: depth))
            case 4,
                5 where depth < 2:
                let inside = pair(at: parent + [name(text)], depth: depth + 1)
                left.append(folder(text, inside.left))
                right.append(folder(text, inside.right))
            default:
                let old = someFile(text)
                let new = changed(old)
                let isLeft = chance(2)
                left.append(isLeft ? new : old)
                right.append(isLeft ? old : new)
            }
        }
        if chance(4) { addCollision(at: parent, &left, &right) }
        if chance(6) { addOtherEncoding(at: parent, &left, &right) }
        if chance(6) { addDeniedFolder(at: parent, &left, &right) }
        return (left, right)
    }

    private mutating func addCollision(at parent: [FileName], _ left: inout [TreeNode], _ right: inout [TreeNode]) {
        let ignoresCase = !options.left.caseSensitive || !options.right.caseSensitive
        let isLeft = chance(2)
        let (mine, other): ([String], [String])
        let isCollision: Bool
        switch Int.random(in: 0..<3, using: &random) {
        case 0:
            // Two names that differ by case, one on each side.
            (mine, other, isCollision) = (["k"], ["K"], ignoresCase)
        case 1:
            // Two on one side, which only a case-sensitive one can hold.
            guard (isLeft ? options.left : options.right).caseSensitive else { return }
            (mine, other, isCollision) = (["m", "M"], chance(2) ? ["m"] : [], ignoresCase)
        default:
            // Both Unicode forms on one side.
            (mine, other, isCollision) = (["\u{E9}", "e\u{301}"], chance(2) ? ["\u{E9}"] : [], true)
        }
        let first = mine.map { someFile($0) }
        let second = other.map { someFile($0) }
        left += isLeft ? first : second
        right += isLeft ? second : first
        guard isCollision else { return }
        let firstPaths = mine.map { parent + [name($0)] }
        let secondPaths = other.map { parent + [name($0)] }
        protected.left += isLeft ? firstPaths : secondPaths
        protected.right += isLeft ? secondPaths : firstPaths
    }

    /// A name in another encoding on one side and its UTF-8 twin on the other: neither may be deleted or overwritten.
    private mutating func addOtherEncoding(
        at parent: [FileName], _ left: inout [TreeNode], _ right: inout [TreeNode]
    ) {
        let isLeft = chance(2)
        var bytes = someFile("")
        bytes.name = otherEncoding
        let twin = someFile("t\u{E9}")
        left.append(isLeft ? bytes : twin)
        right.append(isLeft ? twin : bytes)
        protected.left.append(parent + [isLeft ? otherEncoding : twin.name])
        protected.right.append(parent + [isLeft ? twin.name : otherEncoding])
    }

    /// A folder that cannot be read on one side or both, and maybe something of its name on the other.
    private mutating func addDeniedFolder(
        at parent: [FileName], _ left: inout [TreeNode], _ right: inout [TreeNode]
    ) {
        // Not empty: the side refuses with the first batch of the listing.
        let unreadable = folder("z", [someFile("in"), folder("sub", [someFile("deep")])])
        let partner: TreeNode? =
            switch Int.random(in: 0..<3, using: &random) {
            case 0: folder("z", [someFile("in")])
            case 1: someFile("z")
            default: nil
            }
        let isLeft = chance(2)
        let isBoth = chance(4)
        let other = isBoth ? unreadable : partner
        if let node = isLeft ? unreadable : other { left.append(node) }
        if let node = isLeft ? other : unreadable { right.append(node) }
        let names = parent + [name("z")]
        if isLeft || isBoth { denied.left.append(names) }
        if !isLeft || isBoth { denied.right.append(names) }
        // Whatever is opposite it stays too.
        protected.left.append(names)
        protected.right.append(names)
    }
}

// MARK: - World

/// Two writable sides with their trees, and what the generator knows about them. All names of snapshots, of `denied` and
/// of `protected` are below the root of the tree.
private struct World: Sendable {
    var left: Side
    var right: Side
    let options: Options
    let seed: UInt64
    let roots: (left: [FileName], right: [FileName])
    let denied: (left: [[FileName]], right: [[FileName]])
    var protected: (left: [[FileName]], right: [[FileName]]) = ([], [])

    init(
        _ first: [TreeNode], _ second: [TreeNode], options: Options, seed: UInt64,
        roots: (left: [String], right: [String]) = ([], []),
        denied: (left: [[FileName]], right: [[FileName]]) = ([], [])
    ) async throws {
        (self.options, self.seed) = (options, seed)
        let rootNames = (left: roots.left.map(name), right: roots.right.map(name))
        self.roots = rootNames
        self.denied = (denied.left.map { rootNames.left + $0 }, denied.right.map { rootNames.right + $0 })
        /// With neighbours of every folder on the way, which no sync may touch.
        func around(_ nodes: [TreeNode], _ folders: ArraySlice<String>) -> [TreeNode] {
            guard let first = folders.first else { return nodes }
            return [
                folder(first, around(nodes, folders.dropFirst())), file("beside", seed: 9),
                folder(first + " twin", [file("a", size: 2, seed: 9)]),
            ]
        }
        left = try await Side(around(first, roots.left[...]))
        right = try await Side(around(second, roots.right[...]))
        left.listed = Self.listing(Set(self.denied.left))
        right.listed = Self.listing(Set(self.denied.right))
        left.described = { TimeKind.listed($1) }
        right.described = { TimeKind.listed($1) }
        left.capabilities = options.left
        right.capabilities = options.right
        left.isWritable = true
        right.isWritable = true
    }

    private static func listing(
        _ denied: Set<[FileName]>
    ) -> @Sendable (VFSPath, [Entry]) async throws -> [Entry] {
        { directory, entries in
            if denied.contains(directory.components) { throw VFSError.permissionDenied(directory) }
            return entries.map(TimeKind.listed)
        }
    }

    static func pair(
        _ options: Options, _ random: SeededGenerator, seed: UInt64, roots: (left: [String], right: [String]) = ([], [])
    ) async throws -> World {
        var generator = Generator(random: random, options: options)
        let trees = generator.pair()
        var world = try await World(
            trees.left, trees.right, options: options, seed: seed, roots: roots, denied: generator.denied)
        world.protected = (
            generator.protected.left.map { world.roots.left + $0 },
            generator.protected.right.map { world.roots.right + $0 }
        )
        return world
    }

    var isExcluded: @Sendable (FileName) -> Bool {
        let includeHidden = options.includeHidden
        return { name in
            excludedNames.contains(name.display) || (!includeHidden && name.raw.first == UInt8(ascii: "."))
        }
    }

    private func spec(_ mode: SyncSpec.Mode) throws -> SyncSpec {
        SyncSpec(
            left: Location(fileSystem: .local, path: try VFSPath(components: roots.left)),
            right: Location(fileSystem: .connection(UUID()), path: try VFSPath(components: roots.right)),
            mode: mode, direction: options.direction, compareBy: options.compareBy, exclude: patterns,
            includeHidden: options.includeHidden, preserveModified: options.preserveModified)
    }

    func compare(mode: SyncSpec.Mode? = nil) async throws -> TreeComparison.Result {
        try await SyncEngineTests.compare(try spec(mode ?? options.mode), left, right)
    }

    var simulation: PlanSimulation {
        get throws {
            PlanSimulation(
                left: left, right: right, spec: try spec(options.mode), uploadTime: uploadTime, isExcluded: isExcluded,
                context: "seed \(seed)")
        }
    }

    func snapshots() async throws -> (left: Snapshot, right: Snapshot) {
        (try await snapshot(left.tree), try await snapshot(right.tree))
    }

    func destinationNames(_ entry: SyncPlanEntry) -> [FileName] {
        options.direction == .leftToRight ? entry.rightPath ?? entry.relativePath : entry.relativePath
    }

    /// Decision 9a: whether the source file of an entry is listed without a time. In two-way either file is a source.
    func sourceHasNoTime(_ entry: SyncPlanEntry, in snapshots: (left: Snapshot, right: Snapshot)) -> Bool {
        let onLeft = snapshots.left[roots.left + entry.relativePath]
        let onRight = snapshots.right[roots.right + (entry.rightPath ?? entry.relativePath)]
        let sources =
            options.mode == .twoWay
            ? [onLeft, onRight] : [options.direction == .leftToRight ? onLeft : onRight]
        return sources.contains { $0?.modified?.nanoseconds == TimeKind.none.rawValue }
    }
}
