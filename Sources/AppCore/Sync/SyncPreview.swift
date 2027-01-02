import EngineProtocol
import Foundation
import Observation
import VFS

/// The plan as a tree with the user's changes (ui.md section 9.3). The entries of the engine are never changed.
///
/// Every number is one of items, as `SyncPlan.Counts` has them: a folder that is one entry counts with everything in it.
/// Only `count(_:)` counts entries.
@MainActor @Observable public final class SyncPreview {
    public enum Filter: CaseIterable, Sendable { case all, changes, conflicts }

    public struct Row: Identifiable, Equatable, Sendable {
        public let id: Int  // SyncPlanEntry.index
        public let depth: Int
        public let isExpandable: Bool
        public let isExpanded: Bool
    }

    /// What shows now, flattened. A change of an action leaves it alone.
    public private(set) var rows: [Row] = []
    public var filter = Filter.changes {
        didSet { if filter != oldValue { findRows() } }
    }
    /// Opens the folders, or what it finds could stay hidden.
    public var nameFilter = "" {
        didSet { if nameFilter != oldValue { findRowsInOpenFolders() } }
    }
    /// Review Deletions: what was to be deleted when this was set, whatever `filter` says. Opens the folders too.
    public var onlyDeletions = false {
        didSet {
            guard onlyDeletions != oldValue else { return }
            deleted = onlyDeletions ? Set(tree?.entries.indices.filter { entry($0).losingSide != nil } ?? []) : []
            findRowsInOpenFolders()
        }
    }

    private let spec: SyncSpec
    private var tree: SyncTree?
    private var tally = SyncTally()
    /// By index, only what differs from the plan.
    private var chosen: [Int: SyncPlanEntry.Action] = [:]
    /// Those of `chosen` that the user has changed themselves, and not with a folder above them.
    @ObservationIgnored private var changedByHand: Set<Int> = []
    @ObservationIgnored private var collapsed: Set<Int> = []
    @ObservationIgnored private var deleted: Set<Int> = []
    @ObservationIgnored private var shown = SyncTree.Shown()

    /// Empty until `take`.
    init(spec: SyncSpec) { self.spec = spec }

    /// A complete preview, with its tree built at once. For tests and the performance fixtures of every test target.
    package convenience init(spec: SyncSpec, entries: [SyncPlanEntry]) {
        self.init(spec: spec)
        take(SyncTree(entries))
    }

    /// All entries of the plan.
    func take(_ tree: SyncTree) {
        tally = tree.tally
        self.tree = tree
        findRows()
    }

    // MARK: - Reading

    /// Every page is here.
    public var isComplete: Bool { tree != nil }

    /// With the action that counts now. That of a folder that both sides have is always `skip`.
    public func entry(_ id: Int) -> SyncPlanEntry {
        var entry = entries[id]
        if let action = chosen[id] { entry.choose(action) }
        return entry
    }

    public func isOverridden(_ id: Int) -> Bool { chosen[id] != nil }

    /// Of a folder with entries of its own also what something in it allows. Nothing for what is copied with its folder.
    public func allowedActions(_ id: Int) -> [SyncPlanEntry.Action] {
        guard let tree, !isCopiedWithFolder(id) else { return [] }
        return tree.allowed[id].actions
    }

    /// A folder above it is copied with everything in it, so it has no action of its own.
    public func isCopiedWithFolder(_ id: Int) -> Bool {
        guard let tree else { return false }
        var folder = tree.parents[id]
        while let index = folder {
            if (chosen[index] ?? tree.entries[index].action).isCopy { return true }
            folder = tree.parents[index]
        }
        return false
    }

    /// How many entries the plan has for the filter, without the folders that show only for what is in them.
    public func count(_ filter: Filter) -> Int {
        switch filter {
        case .all: entries.count
        case .changes: tree?.changes ?? 0
        case .conflicts: tree?.conflicts ?? 0
        }
    }

    /// What Run would do now.
    public var counts: SyncPlan.Counts { tally.counts }
    /// Everything that is copied, updated or deleted.
    public var actionCount: Int { counts.copy.addingUpToMax(counts.update).addingUpToMax(counts.delete) }
    /// By the side that loses them; together `counts.delete`.
    public var deletions: [SyncSide: Int] { [.left: tally.leftDeletions, .right: tally.rightDeletions] }

    /// Mirror would delete everything on the other side.
    public var isSourceEmpty: Bool {
        guard let tree, spec.mode == .mirror else { return false }
        return spec.direction == .leftToRight ? !tree.hasLeft : !tree.hasRight
    }

    /// By index, only those that differ from the plan.
    package var overrides: [SyncOverride] {
        chosen.sorted { $0.key < $1.key }.map { SyncOverride(entryIndex: $0.key, action: $0.value) }
    }

    private var entries: [SyncPlanEntry] { tree?.entries ?? [] }

    // MARK: - Actions

    /// Leaves out what does not allow it. That of a folder applies to what is in it too, except rows that the user has
    /// changed. It copies no identical ones: that would change nothing.
    public func setAction(_ action: SyncPlanEntry.Action, for ids: Set<Int>) { change(ids, to: action) }

    /// Off is `skip`, on gives the action of the plan back.
    public func setIncluded(_ isIncluded: Bool, for ids: Set<Int>) { change(ids, to: isIncluded ? nil : .skip) }

    /// Nil is the action of the plan.
    private func change(_ ids: Set<Int>, to action: SyncPlanEntry.Action?) {
        guard let tree else { return }
        var chosen = chosen
        var changed: [Int] = []
        var end = 0
        for start in ids.map({ tree.places[$0] }).sorted() where start >= end {
            guard !isCopiedWithFolder(tree.order[start]) else { continue }
            end = tree.ends[start]
            /// The end of a folder that is copied with everything in it.
            var copiedEnd = start
            for place in start..<end {
                let index = tree.order[place]
                let planned = tree.entries[index].action
                let isFolder = tree.ends[place] > place + 1
                let isIdentical = tree.entries[index].difference == .identical && !ids.contains(index)
                // One that the user has changed keeps its mark, and is not copied a second time either.
                if place < copiedEnd, changedByHand.contains(index) {
                    if (chosen[index] ?? planned) != .skip { changed.append(index) }
                    chosen[index] = planned == .skip ? nil : .skip
                } else if ids.contains(index) || !changedByHand.contains(index) {
                    var new = chosen[index] ?? planned
                    if place < copiedEnd {
                        new = .skip
                    } else if isIdentical, action?.isCopy == true {
                        new = planned
                    } else if let action, tree.allows(action, index) {
                        new = action
                    } else if action == nil || isFolder {
                        new = planned
                    }
                    if new != chosen[index] ?? planned { changed.append(index) }
                    chosen[index] = new == planned ? nil : new
                    if ids.contains(index), new != planned {
                        changedByHand.insert(index)
                    } else {
                        changedByHand.remove(index)
                    }
                }
                // Only one that Mirror keeps has entries in it and can be copied itself.
                if isFolder, (chosen[index] ?? planned).isCopy { copiedEnd = max(copiedEnd, tree.ends[place]) }
            }
        }
        guard !changed.isEmpty else { return }
        let old = changed.map(entry)
        self.chosen = chosen
        if tally.isFull {
            tally = SyncTally(entries.indices.lazy.map { self.entry($0) })
        } else {
            var tally = tally
            for entry in old { tally.remove(entry) }
            for index in changed { tally.add(entry(index)) }
            self.tally = tally
        }
    }

    // MARK: - Rows

    /// Shows everything that Run would delete now, also when deletions show already.
    public func reviewDeletions() {
        nameFilter = ""
        onlyDeletions = false
        onlyDeletions = true
    }

    public func setExpanded(_ isExpanded: Bool, _ id: Int) {
        if isExpanded { collapsed.remove(id) } else { collapsed.insert(id) }
        layOutRows()
    }

    private func findRowsInOpenFolders() {
        collapsed = []
        findRows()
    }

    /// Goes by the plan and not by the user's changes, so that a row does not vanish under the pointer.
    private func findRows() {
        guard let tree else { return }
        shown = tree.shown { index in
            if onlyDeletions {
                guard deleted.contains(index) else { return false }
            } else {
                switch filter {
                case .all: break
                case .changes: guard tree.isChange[index] else { return false }
                case .conflicts: guard tree.entries[index].isConflict else { return false }
                }
            }
            return nameFilter.isEmpty || tree.entries[index].hasName(containing: nameFilter)
        }
        layOutRows()
    }

    private func layOutRows() {
        guard let tree else { return }
        rows = tree.rows(shown, collapsed: collapsed)
    }
}

/// The entries of a plan in the order in which they show. Made off the main actor.
struct SyncTree: Sendable {
    /// Which rows show, by index.
    struct Shown: Sendable {
        var isShown: [Bool] = []
        var hasSomethingInside: [Bool] = []
    }

    struct Allowed: OptionSet, Sendable {
        let rawValue: UInt8
        private static let all: [SyncPlanEntry.Action] = [
            .copyToRight, .copyToLeft, .deleteLeft, .deleteRight, .skip,
        ]

        /// The first two of `all`.
        static let copies = Allowed(rawValue: 0b11)

        init(rawValue: UInt8) { self.rawValue = rawValue }

        init(where isAllowed: (SyncPlanEntry.Action) -> Bool) {
            rawValue = Self.all.indices.reduce(0) { $0 | (isAllowed(Self.all[$1]) ? 1 << $1 : 0) }
        }

        var actions: [SyncPlanEntry.Action] { Self.all.indices.filter { rawValue & 1 << $0 != 0 }.map { Self.all[$0] } }
    }

    /// The index of an entry is its place here.
    let entries: [SyncPlanEntry]
    /// Indexes, a folder before what is in it, and siblings by name.
    let order: [Int]
    /// Where each entry is in `order`.
    let places: [Int]
    /// By the place in `order`: the place after everything in it.
    let ends: [Int]

    // By index.
    private let depths: [Int]
    let parents: [Int?]
    let isChange: [Bool]
    let allowed: [Allowed]

    let changes: Int
    let conflicts: Int
    let tally: SyncTally
    let hasLeft: Bool
    let hasRight: Bool

    @concurrent static func make(_ pages: [[SyncPlanEntry]]) async -> SyncTree { SyncTree(pages.flatMap(\.self)) }

    /// A folder comes before what is in it, as in every plan.
    init(_ entries: [SyncPlanEntry]) {
        self.entries = entries
        var folders: [[FileName]: Int] = [:]
        var parents: [Int?] = []
        var depths: [Int] = []
        var children: [Int: [Int]] = [:]
        var top: [Int] = []
        for (index, entry) in entries.enumerated() {
            let parent = folders[Array(entry.relativePath.dropLast())]
            parents.append(parent)
            depths.append(parent.map { depths[$0] + 1 } ?? 0)
            if let parent { children[parent, default: []].append(index) } else { top.append(index) }
            if entry.left?.kind == .directory || entry.right?.kind == .directory {
                folders[entry.relativePath] = index
            }
        }

        let keys = entries.map { NameKey($0.relativePath.last?.display ?? "") }
        func precedes(_ first: Int, _ second: Int) -> Bool {
            var order = NameKey.compare(keys[first], keys[second])
            if order == 0, let name = entries[first].relativePath.last, let other = entries[second].relativePath.last {
                order = name.display.localizedStandardCompare(other.display).rawValue
            }
            return order == 0 ? first < second : order < 0
        }
        var order: [Int] = []
        var places = [Int](repeating: 0, count: entries.count)
        order.reserveCapacity(entries.count)
        // The next one is last. Not recursive, because a server can send a tree of any depth.
        var next = Array(top.sorted(by: precedes).reversed())
        while let index = next.popLast() {
            places[index] = order.count
            order.append(index)
            if let inside = children[index] { next += inside.sorted(by: precedes).reversed() }
        }

        var allowed = entries.indices.map { index in
            Allowed { Self.allows($0, entries[index], in: parents[index].map { entries[$0] }) }
        }
        var ends = Array(1..<(order.count + 1))
        for index in order.reversed() {
            guard let parent = parents[index] else { continue }
            // A folder copies nothing that is identical.
            let isIdentical = entries[index].difference == .identical && places[index] + 1 == ends[places[index]]
            allowed[parent].formUnion(isIdentical ? allowed[index].subtracting(.copies) : allowed[index])
            ends[places[parent]] = max(ends[places[parent]], ends[places[index]])
        }

        self.order = order
        self.places = places
        self.ends = ends
        self.depths = depths
        self.parents = parents
        self.allowed = allowed
        isChange = entries.map {
            $0.action != .skip || $0.isConflict || $0.difference == .unreadable || !$0.reason.isEmpty
        }
        changes = isChange.count { $0 }
        conflicts = entries.count(where: \.isConflict)
        tally = SyncTally(entries)
        hasLeft = entries.contains { $0.left != nil }
        hasRight = entries.contains { $0.right != nil }
    }

    func allows(_ action: SyncPlanEntry.Action, _ index: Int) -> Bool {
        Self.allows(action, entries[index], in: parents[index].map { entries[$0] })
    }

    /// What is in a folder that only one side has, because Mirror keeps it, cannot be copied without the folder.
    private static func allows(
        _ action: SyncPlanEntry.Action, _ entry: SyncPlanEntry, in folder: SyncPlanEntry?
    ) -> Bool {
        guard entry.allows(action) else { return false }
        guard let folder else { return true }
        return switch action {
        case .copyToLeft: folder.left?.kind == .directory
        case .copyToRight: folder.right?.kind == .directory
        case .deleteLeft, .deleteRight, .skip: true
        }
    }

    /// Those that match, with the folders above them.
    func shown(where isMatch: (Int) -> Bool) -> Shown {
        let none = [Bool](repeating: false, count: entries.count)
        var shown = Shown(isShown: none, hasSomethingInside: none)
        for index in order.reversed() where shown.hasSomethingInside[index] || isMatch(index) {
            shown.isShown[index] = true
            if let parent = parents[index] { shown.hasSomethingInside[parent] = true }
        }
        return shown
    }

    func rows(_ shown: Shown, collapsed: Set<Int>) -> [SyncPreview.Row] {
        var rows: [SyncPreview.Row] = []
        var place = 0
        while place < order.count {
            let index = order[place]
            let isCollapsed = collapsed.contains(index)
            if shown.isShown[index] {
                let isExpandable = shown.hasSomethingInside[index]
                rows.append(
                    SyncPreview.Row(
                        id: index, depth: depths[index], isExpandable: isExpandable,
                        isExpanded: isExpandable && !isCollapsed))
            }
            place = isCollapsed || !shown.isShown[index] ? ends[place] : place + 1
        }
        return rows
    }
}

/// The counts of a plan, with the deletions of each side. They stop at the maximum of their types.
struct SyncTally: Equatable, Sendable {
    private(set) var counts = SyncPlan.Counts()
    private(set) var leftDeletions = 0
    private(set) var rightDeletions = 0

    init() {}

    init(_ entries: some Sequence<SyncPlanEntry>) { for entry in entries { add(entry) } }

    /// A number that may be too small. Nothing can be taken away from it.
    var isFull: Bool {
        [counts.copy, counts.update, counts.delete].contains(.max) || counts.bytesToCopy == .max
    }

    mutating func add(_ entry: SyncPlanEntry) {
        counts.add(entry)
        switch entry.losingSide {
        case .left: leftDeletions = leftDeletions.addingUpToMax(SyncPlan.Counts.counting([entry]).delete)
        case .right: rightDeletions = rightDeletions.addingUpToMax(SyncPlan.Counts.counting([entry]).delete)
        case nil: break
        }
    }

    /// One that has been added with the same action. Not when `isFull`.
    mutating func remove(_ entry: SyncPlanEntry) {
        let share = SyncTally([entry])
        counts.copy -= share.counts.copy
        counts.update -= share.counts.update
        counts.delete -= share.counts.delete
        counts.conflict -= share.counts.conflict
        counts.identical -= share.counts.identical
        counts.error -= share.counts.error
        counts.bytesToCopy -= share.counts.bytesToCopy
        leftDeletions -= share.leftDeletions
        rightDeletions -= share.rightDeletions
    }
}

extension SyncPlanEntry {
    /// The side that something is deleted from, also to make room for a copy of another kind.
    fileprivate var losingSide: SyncSide? {
        switch action {
        case .deleteLeft: .left
        case .deleteRight: .right
        case .copyToLeft: difference == .typeMismatch ? .left : nil
        case .copyToRight: difference == .typeMismatch ? .right : nil
        case .skip: nil
        }
    }

    /// A conflict that got an action is none any more. The reason stays.
    fileprivate mutating func choose(_ action: Action) {
        self.action = action
        if action != .skip { isConflict = false }
    }

    fileprivate func hasName(containing text: String) -> Bool {
        relativePath.last?.display.localizedStandardContains(text) == true
            || rightPath?.last?.display.localizedStandardContains(text) == true
    }
}

extension SyncPlanEntry.Action {
    fileprivate var isCopy: Bool { self == .copyToLeft || self == .copyToRight }
}

extension Int {
    fileprivate func addingUpToMax(_ other: Int) -> Int {
        let (sum, isTooMuch) = addingReportingOverflow(other)
        return isTooMuch ? .max : sum
    }
}
