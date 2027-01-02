import EngineProtocol
import Foundation
import SyncEngine
import TestSupport
import Testing
import VFS

/// The cases of transfers.md sections 18.4 and 18.5, through whole comparisons.
@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Sync_EdgeCases {
    typealias Mode = SyncSpec.Mode
    typealias Direction = SyncSpec.Direction

    static let modes: [Mode] = [.oneWay, .twoWay, .mirror]
    static let directions: [Direction] = [.leftToRight, .rightToLeft]

    /// A comparison in which `source` is the side that is copied from.
    private func plan(
        from source: Side, to destination: Side, _ mode: Mode = .mirror, _ direction: Direction,
        exclude: [String] = [], includeHidden: Bool = true, preserveModified: Bool = true
    ) async throws -> TreeComparison.Result {
        let isToRight = direction == .leftToRight
        return try await compare(
            isToRight ? source : destination, isToRight ? destination : source, mode, direction, exclude: exclude,
            includeHidden: includeHidden, preserveModified: preserveModified)
    }

    // MARK: - Clock skew

    /// What is expected of one pair. The left side is local and the right one is remote.
    struct Cell: Equatable, Sendable {
        var difference: SyncPlanEntry.Difference
        var action: SyncPlanEntry.Action
        var reason: PlanReason?

        static let same = Cell(difference: .identical, action: .skip)
        /// The local file seems newer, and goes to the remote side.
        static let push = Cell(difference: .leftNewer, action: .copyToRight)
        /// The remote file seems newer, and goes to the local side.
        static let pull = Cell(difference: .rightNewer, action: .copyToLeft)
        /// The destination seems newer, and stays.
        static let keepLocal = Cell(difference: .leftNewer, action: .skip, reason: .destinationNewer)
        static let keepRemote = Cell(difference: .rightNewer, action: .skip, reason: .destinationNewer)
        /// The destination seems newer, and Mirror overwrites it.
        static let resetLocal = Cell(difference: .leftNewer, action: .copyToLeft, reason: .destinationWasNewer)
        static let resetRemote = Cell(difference: .rightNewer, action: .copyToRight, reason: .destinationWasNewer)
    }

    struct SkewRow: Sendable, CustomTestStringConvertible {
        var scenario: String
        /// The true times after `noon`.
        var local: Int64
        var remote: Int64
        /// How wrong the clock of the remote side is; each of them gives the same cells.
        var skews: [Int64]
        var hasEqualSizes: Bool
        /// Whether the remote side keeps times.
        var keepsTimes: Bool
        var oneWayToRemote: Cell
        var oneWayToLocal: Cell
        var twoWay: Cell
        var mirrorToRemote: Cell
        var mirrorToLocal: Cell

        init(
            _ scenario: String, local: Int64, remote: Int64, _ skews: [Int64], sizes hasEqualSizes: Bool,
            keeps keepsTimes: Bool, _ cells: (Cell, Cell, Cell, Cell, Cell)
        ) {
            (self.scenario, self.local, self.remote, self.skews) = (scenario, local, remote, skews)
            (self.hasEqualSizes, self.keepsTimes) = (hasEqualSizes, keepsTimes)
            (oneWayToRemote, oneWayToLocal, twoWay, mirrorToRemote, mirrorToLocal) = cells
        }

        var testDescription: String {
            "\(scenario), skew \(skews), \(hasEqualSizes ? "equal" : "different") sizes, "
                + "\(keepsTimes ? "keeps" : "does not keep") times"
        }
    }

    private static let ahead: [Int64] = [300, 3_600]
    private static let behind: [Int64] = [-300, -3_600]
    private static let (equal, different) = (true, false)
    private static let (keeps, forgets) = (true, false)

    /// The cells are in the order one-way to the remote side, one-way to the local side, two-way, Mirror to the remote
    /// side, Mirror to the local side. What the remote side shows is the true time plus the skew.
    ///
    /// Known limit, decision 10: a file that is newer by less than the skew looks older. Nothing in two listings can
    /// tell, so in the cells marked LIMIT the older file wins, and in those marked MISSED a change is not seen.
    static let skewRows: [SkewRow] = [
        // A: unchanged, and the time was kept, so the skew is in neither time. An unchanged pair has one size, and a
        // side that forgets times cannot have kept one: those cells do not exist.
        SkewRow(
            "A unchanged, time kept", local: 0, remote: 0, [0], sizes: equal, keeps: keeps,
            (.same, .same, .same, .same, .same)),

        // B: unchanged, uploaded one minute after the change. Again there is one size, and only a side that forgets
        // times. What is copied here has the same content.
        SkewRow(
            "B unchanged, time of upload", local: 0, remote: 60, ahead, sizes: equal, keeps: forgets,
            (.same, .pull, .same, .same, .pull)),
        SkewRow(
            "B unchanged, time of upload", local: 0, remote: 60, behind, sizes: equal, keeps: forgets,
            (.push, .keepLocal, .same, .push, .resetLocal)),

        // C: the remote file is newer by more than any skew, so only Mirror overwrites it.
        SkewRow(
            "C remote newer by 2 h", local: 0, remote: 7_200, ahead + behind, sizes: equal, keeps: keeps,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "C remote newer by 2 h", local: 0, remote: 7_200, ahead + behind, sizes: different, keeps: keeps,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "C remote newer by 2 h", local: 0, remote: 7_200, ahead + behind, sizes: equal, keeps: forgets,
            (.same, .pull, .same, .same, .pull)),
        SkewRow(
            "C remote newer by 2 h", local: 0, remote: 7_200, ahead + behind, sizes: different, keeps: forgets,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),

        // D: the local file is.
        SkewRow(
            "D local newer by 2 h", local: 7_200, remote: 0, ahead + behind, sizes: equal, keeps: keeps,
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "D local newer by 2 h", local: 7_200, remote: 0, ahead + behind, sizes: different, keeps: keeps,
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "D local newer by 2 h", local: 7_200, remote: 0, ahead + behind, sizes: equal, keeps: forgets,
            (.push, .keepLocal, .same, .push, .resetLocal)),
        SkewRow(
            "D local newer by 2 h", local: 7_200, remote: 0, ahead + behind, sizes: different, keeps: forgets,
            (.push, .keepLocal, .push, .push, .resetLocal)),

        // E: the remote file is newer by one minute, less than every skew.
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, ahead, sizes: equal, keeps: keeps,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, ahead, sizes: different, keeps: keeps,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, ahead, sizes: equal, keeps: forgets,
            (.same, .pull, .same, .same, .pull)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, ahead, sizes: different, keeps: forgets,
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, behind, sizes: equal, keeps: keeps,
            // LIMIT, decision 10: one-way to the remote side and two-way.
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, behind, sizes: different, keeps: keeps,
            // LIMIT, decision 10: one-way to the remote side and two-way.
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, behind, sizes: equal, keeps: forgets,
            // LIMIT, decision 10: one-way to the remote side.
            (.push, .keepLocal, .same, .push, .resetLocal)),
        SkewRow(
            "E remote newer by 1 min", local: 0, remote: 60, behind, sizes: different, keeps: forgets,
            // LIMIT, decision 10: one-way to the remote side and two-way.
            (.push, .keepLocal, .push, .push, .resetLocal)),

        // F: the local file is.
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, ahead, sizes: equal, keeps: keeps,
            // LIMIT, decision 10: one-way to the local side and two-way.
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, ahead, sizes: different, keeps: keeps,
            // LIMIT, decision 10: one-way to the local side and two-way.
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, ahead, sizes: equal, keeps: forgets,
            // LIMIT, decision 10: one-way to the local side. MISSED: one-way and Mirror to the remote side.
            (.same, .pull, .same, .same, .pull)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, ahead, sizes: different, keeps: forgets,
            // LIMIT, decision 10: one-way to the local side and two-way.
            (.keepRemote, .pull, .pull, .resetRemote, .pull)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, behind, sizes: equal, keeps: keeps,
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, behind, sizes: different, keeps: keeps,
            (.push, .keepLocal, .push, .push, .resetLocal)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, behind, sizes: equal, keeps: forgets,
            (.push, .keepLocal, .same, .push, .resetLocal)),
        SkewRow(
            "F local newer by 1 min", local: 60, remote: 0, behind, sizes: different, keeps: forgets,
            (.push, .keepLocal, .push, .push, .resetLocal)),
    ]

    @Test("What a wrong clock of the remote side does", arguments: skewRows)
    func clockSkew(row: SkewRow) async throws {
        let local = try await Side([file("a", size: 1, time(noon + row.local))])
        for skew in row.skews {
            var remote = try await Side([
                file("a", size: row.hasEqualSizes ? 1 : 2, time(noon + row.remote + skew))
            ])
            remote.capabilities.setModified = row.keepsTimes
            remote.capabilities.setModifiedOnWrite = row.keepsTimes
            let runs: [(Mode, Direction, Cell)] = [
                (.oneWay, .leftToRight, row.oneWayToRemote), (.oneWay, .rightToLeft, row.oneWayToLocal),
                (.twoWay, .leftToRight, row.twoWay), (.twoWay, .rightToLeft, row.twoWay),
                (.mirror, .leftToRight, row.mirrorToRemote), (.mirror, .rightToLeft, row.mirrorToLocal),
            ]
            for (mode, direction, expected) in runs {
                let entry = try #require(try await compare(local, remote, mode, direction).entries.first)
                #expect(
                    Cell(
                        difference: entry.difference, action: entry.action, reason: PlanReason(rawValue: entry.reason))
                        == expected, "\(mode) \(direction), skew \(skew)")
                #expect(!entry.isConflict)
            }
        }
    }

    /// A daylight-saving error shows in a listing that has no zone, such as that of `LIST`.
    @Test("An unchanged file whose listing has no zone and is an hour off is identical", arguments: modes, directions)
    func daylightSaving(mode: Mode, direction: Direction) async throws {
        let local = try await Side([file("a")])
        for skew: Int64 in [3_600, -3_600] {
            let zoneless = time(noon + skew, zoneKnown: false)
            #expect(
                try await compare(local, try await listing(zoneless), mode, direction).rows == ["a: identical skip"])
            // Of another size it is a change, but nothing says on which side: only Mirror decides.
            let changed = try await compare(local, try await listing(zoneless, size: 2), mode, direction)
            let copy = direction == .leftToRight ? "copyToRight" : "copyToLeft"
            #expect(
                changed.rows == [
                    mode == .mirror
                        ? "a: differentUndetermined \(copy) orderUnclear"
                        : "a: differentUndetermined skip orderUnclear !"
                ])
        }
        // Five minutes are no zone, so they are not taken for one.
        for skew: Int64 in [300, -300] {
            let entry = try #require(
                try await compare(local, try await listing(time(noon + skew, zoneKnown: false)), mode, direction)
                    .entries.first)
            #expect(entry.difference == .differentUndetermined)
            #expect(entry.isConflict == (mode != .mirror))
        }
    }

    /// A side with the file `a`, listed with this time.
    private func listing(_ modified: Timestamp, size: UInt64 = 1) async throws -> Side {
        var side = try await Side([file("a", size: size)])
        side.listed = { _, entries in entries.map { $0.with(size: $0.size, modified: modified) } }
        return side
    }

    // MARK: - Times that say little

    /// `modified` is relative to that of the source.
    private func planToSideWithoutTimes(
        size: UInt64 = 1, _ modified: Int64, _ mode: Mode, _ direction: Direction, preserveModified: Bool
    ) async throws -> [String] {
        let source = try await Side([file("a")])
        var destination = try await Side([file("a", size: size, time(noon + modified))])
        // Switching the option off has the same effect as a side that cannot.
        destination.capabilities.setModified = !preserveModified
        destination.capabilities.setModifiedOnWrite = !preserveModified
        return try await plan(
            from: source, to: destination, mode, direction, preserveModified: preserveModified
        ).rows
    }

    @Test(
        "On a destination that keeps no times, a later time of an equal-size file is that of the upload",
        arguments: directions, [true, false])
    func destinationWithoutTimes(direction: Direction, preserveModified: Bool) async throws {
        func rows(size: UInt64 = 1, _ modified: Int64, _ mode: Mode) async throws -> [String] {
            try await planToSideWithoutTimes(
                size: size, modified, mode, direction, preserveModified: preserveModified)
        }
        let isToRight = direction == .leftToRight
        let copy = isToRight ? "copyToRight" : "copyToLeft"
        let sourceNewer = isToRight ? "leftNewer" : "rightNewer"
        let destinationNewer = isToRight ? "rightNewer" : "leftNewer"
        for mode in [Mode.oneWay, .mirror] {
            #expect(try await rows(86_400, mode) == ["a: identical skip"])
            #expect(try await rows(-600, mode) == ["a: \(sourceNewer) \(copy)"])
        }
        #expect(try await rows(size: 2, 600, .oneWay) == ["a: \(destinationNewer) skip destinationNewer"])
        #expect(try await rows(size: 2, 600, .mirror) == ["a: \(destinationNewer) \(copy) destinationWasNewer"])
    }

    @Test("In two-way mode with such a side, sizes decide, and 60 s keep it from guessing", arguments: [true, false])
    func twoWayWithoutTimes(preserveModified: Bool) async throws {
        func rows(size: UInt64 = 1, _ modified: Int64) async throws -> [String] {
            try await planToSideWithoutTimes(
                size: size, modified, .twoWay, .leftToRight, preserveModified: preserveModified)
        }
        #expect(try await rows(86_400) == ["a: identical skip"])
        #expect(try await rows(-86_400) == ["a: identical skip"])
        #expect(try await rows(size: 2, 59) == ["a: differentUndetermined skip orderUnclear !"])
        #expect(try await rows(size: 2, -59) == ["a: differentUndetermined skip orderUnclear !"])
        #expect(try await rows(size: 2, 60) == ["a: rightNewer copyToLeft"])
        #expect(try await rows(size: 2, -60) == ["a: leftNewer copyToRight"])
    }

    /// Decision 9: nothing says that these have not changed. Mirror copies them on every run.
    @Test("A source that has no time, or none with a zone")
    func sourceWithoutTime() async throws {
        func rows(_ source: Timestamp?, uploaded: Int64, _ mode: Mode) async throws -> [String] {
            var left = try await Side([file("a")])
            left.listed = { _, entries in entries.map { $0.with(size: $0.size, modified: source) } }
            var right = try await Side([file("a", time(noon + uploaded))])
            right.capabilities.setModified = false
            right.capabilities.setModifiedOnWrite = false
            return try await compare(left, right, mode).rows
        }
        let zoneless = time(noon, zoneKnown: false)
        // Less than 14 h could be the zone.
        for (source, uploaded) in [(nil, 600), (zoneless, 5 * 3_600 + 600)] as [(Timestamp?, Int64)] {
            #expect(
                try await rows(source, uploaded: uploaded, .mirror)
                    == ["a: differentUndetermined copyToRight orderUnclear"])
            #expect(
                try await rows(source, uploaded: uploaded, .oneWay)
                    == ["a: differentUndetermined skip orderUnclear !"])
        }
        for mode in [Mode.mirror, .oneWay] {
            #expect(try await rows(zoneless, uploaded: 14 * 3_600 + 600, mode) == ["a: identical skip"])
        }
    }

    // MARK: - Exclusions

    @Test("Excluded items are in no entry and in no count, and are not read", arguments: modes, directions)
    func excluded(mode: Mode, direction: Direction) async throws {
        let one = [
            file(".DS_Store"), folder("node_modules", [file("x")]), file("both.tmp"),
            folder("kept", [file("a.tmp"), file("y", size: 5)]),
        ]
        // Of another size and another kind.
        let other = [
            file("other.tmp"), folder("both.tmp", [file("x")]), folder(".git"), folder("kept", [file("y", size: 5)]),
        ]
        for (source, destination) in [(one, other), (other, one)] {
            let (source, destination) = (try await Side(source), try await Side(destination))
            // Reading them would fail.
            for side in [source, destination] {
                for name in ["node_modules", ".git", "both.tmp"] { await side.tree.deny(path(name)) }
            }
            let result = try await plan(
                from: source, to: destination, mode, direction, exclude: Exclusions.defaultPatterns)
            #expect(result.rows == ["kept: identical skip", "kept/y: identical skip"])
            #expect(result.plan.counts == SyncPlan.Counts(identical: 2))
        }
    }

    @Test("Our own temporary files are excluded although no pattern is given", arguments: modes, directions)
    func fixedPatterns(mode: Mode, direction: Direction) async throws {
        let source = try await Side([file(".a.cfmpart")])
        let destination = try await Side([file(".b.cfmold"), file(".cfm-1"), folder(".Trashes", [file("x")])])
        let result = try await plan(from: source, to: destination, mode, direction)
        #expect(result.entries.isEmpty)
        #expect(result.plan.counts == SyncPlan.Counts())
    }

    @Test("Mirror keeps a folder that holds an excluded item, and deletes the rest of it", arguments: directions)
    func excludedInsideDeletedFolder(direction: Direction) async throws {
        let only = direction == .leftToRight ? "rightOnly" : "leftOnly"
        let delete = direction == .leftToRight ? "deleteRight" : "deleteLeft"
        let destination = try await Side([
            folder(
                "gone",
                [
                    file("x"), folder("deep", [folder("deeper", [file(".DS_Store"), file("y")])]),
                    folder("plain", [file("z", size: 3)]),
                ]),
            folder("empty", [file(".DS_Store")]),
        ])
        let result = try await plan(
            from: Side(), to: destination, direction: direction, exclude: Exclusions.defaultPatterns)
        #expect(
            Set(result.rows) == [
                "gone: \(only) skip containsExcluded", "gone/x: \(only) \(delete)",
                "gone/deep: \(only) skip containsExcluded", "gone/deep/deeper: \(only) skip containsExcluded",
                "gone/deep/deeper/y: \(only) \(delete)", "gone/plain: \(only) \(delete)",
                "empty: \(only) skip containsExcluded",
            ])
        #expect(result.entries.count == 7)
        #expect(result.entries.map(\.index) == Array(result.entries.indices))
        for entry in result.entries {
            let isPlain = entry.relativePath == path("gone", "plain").components
            let plain = SyncPlanEntry.Contents(items: 1, bytes: 3, newest: time(noon, .nanosecond))
            #expect(entry.contents == (isPlain ? plain : nil))
        }
        // x, y, plain and z.
        #expect(result.plan.counts == SyncPlan.Counts(delete: 4))
    }

    @Test("A folder that Mirror keeps is read once, however deep the excluded item is", arguments: directions)
    func keptFoldersAreReadOnce(direction: Direction) async throws {
        let read = Recorder<VFSPath>()
        var destination = try await Side([
            folder("a", [folder("b", [folder("c", [file(".DS_Store"), file("x")])])])
        ])
        destination.listed = { directory, entries in
            read.append(directory)
            return entries
        }
        let result = try await plan(
            from: Side(), to: destination, direction: direction, exclude: Exclusions.defaultPatterns)
        #expect(result.plan.counts == SyncPlan.Counts(delete: 1))
        #expect(result.entries.count == 4)
        #expect(read.values == [.root, path("a"), path("a", "b"), path("a", "b", "c")])
    }

    @Test("A folder that is copied leaves out what is excluded in it", arguments: modes, directions)
    func excludedInsideCopiedFolder(mode: Mode, direction: Direction) async throws {
        let source = try await Side([
            folder("new", [file(".DS_Store"), folder(".git", [file("x")]), file("y", size: 3)])
        ])
        let result = try await plan(
            from: source, to: Side(), mode, direction, exclude: Exclusions.defaultPatterns)
        #expect(
            result.rows == [direction == .leftToRight ? "new: leftOnly copyToRight" : "new: rightOnly copyToLeft"])
        #expect(
            result.entries[0].contents
                == SyncPlanEntry.Contents(items: 1, bytes: 3, excluded: 2, newest: time(noon, .nanosecond)))
        #expect(result.plan.counts == SyncPlan.Counts(copy: 2, bytesToCopy: 3))
    }

    @Test("Where Mirror does not delete, such a folder is one entry", arguments: [Mode.oneWay, .twoWay])
    func excludedWithoutDeletion(mode: Mode) async throws {
        let right = try await Side([folder("a", [file(".DS_Store"), file("x")])])
        let result = try await compare(Side(), right, mode, exclude: Exclusions.defaultPatterns)
        #expect(result.rows == [mode == .oneWay ? "a: rightOnly skip" : "a: rightOnly copyToLeft"])
        #expect(
            result.entries[0].contents
                == SyncPlanEntry.Contents(items: 1, bytes: 1, excluded: 1, newest: time(noon, .nanosecond)))
    }

    @Test("An item that is hidden on one side only is excluded on both", arguments: directions, [true, false])
    func hiddenOnOneSide(direction: Direction, isSourceHidden: Bool) async throws {
        // Names that differ by case belong together too, so they are matched before anything is left out.
        var source = try await Side([file("a", size: 2), file("README")])
        var destination = try await Side([file("a"), file("ReadMe")])
        source.capabilities.caseSensitive = false
        let hide: @Sendable (VFSPath, [Entry]) -> [Entry] = { _, entries in
            entries.map { $0.with(size: $0.size, modified: $0.modified, isHidden: true) }
        }
        if isSourceHidden { source.listed = hide } else { destination.listed = hide }
        let excluded = try await plan(from: source, to: destination, direction: direction, includeHidden: false)
        #expect(excluded.rows == [])
        #expect(excluded.plan.counts == SyncPlan.Counts())
        #expect(try await plan(from: source, to: destination, direction: direction).entries.count == 2)
    }

    @Test("Hidden items that only the destination has are not deleted", arguments: directions)
    func hiddenOnDestination(direction: Direction) async throws {
        let destination = try await Side([file(".a"), folder("b", [file(".c")])])
        let result = try await plan(from: Side(), to: destination, direction: direction, includeHidden: false)
        #expect(
            result.rows == [
                direction == .leftToRight ? "b: rightOnly skip containsExcluded" : "b: leftOnly skip containsExcluded"
            ])
        #expect(try await plan(from: Side(), to: destination, direction: direction).plan.counts.delete == 3)
    }

    @Test("A path pattern is held against the path of its own side")
    func pathPatternOfOneSide() async throws {
        // The same folder in two normalisations.
        let left = try await Side([folder("\u{E9}", [file("x")])])
        let right = try await Side([folder("e\u{301}", [file("x"), file("y")])])
        #expect(
            try await compare(left, right, .mirror, exclude: ["é/x"]).rows
                == ["é: identical skip", "é/y: rightOnly deleteRight"])
    }

    // MARK: - Kinds

    @Test("A file replaced by a folder, and the reverse", arguments: directions)
    func fileAndFolder(direction: Direction) async throws {
        let copy = direction == .leftToRight ? "copyToRight" : "copyToLeft"
        let aFile = try await Side([file("a", size: 7)])
        let aFolder = try await Side([folder("a", [file("x", size: 3), file("y", size: 4)])])
        for (source, destination) in [(aFile, aFolder), (aFolder, aFile)] {
            for mode in [Mode.oneWay, .twoWay] {
                let result = try await plan(from: source, to: destination, mode, direction)
                #expect(result.rows == ["a: typeMismatch skip !"])
                #expect(result.plan.counts == SyncPlan.Counts(conflict: 1))
            }
        }
        let toFile = try await plan(from: aFile, to: aFolder, direction: direction)
        #expect(toFile.rows == ["a: typeMismatch \(copy)"])
        #expect(toFile.plan.counts == SyncPlan.Counts(copy: 1, delete: 3, bytesToCopy: 7))
        let toFolder = try await plan(from: aFolder, to: aFile, direction: direction)
        #expect(toFolder.rows == ["a: typeMismatch \(copy)"])
        #expect(toFolder.plan.counts == SyncPlan.Counts(copy: 3, delete: 1, bytesToCopy: 7))
    }

    @Test("A folder in the way of a file is kept when it holds something excluded or unreadable", arguments: directions)
    func folderInTheWay(direction: Direction) async throws {
        let copy = direction == .leftToRight ? "copyToRight" : "copyToLeft"
        let aFile = try await Side([file("a")])
        let aFolder = try await Side([folder("a", [folder("b", [file(".DS_Store")])])])
        func result(from source: Side, to destination: Side) async throws -> TreeComparison.Result {
            try await plan(from: source, to: destination, direction: direction, exclude: Exclusions.defaultPatterns)
        }
        let kept = try await result(from: aFile, to: aFolder)
        #expect(kept.rows == ["a: typeMismatch skip containsExcluded !"])
        #expect(kept.entries[0].contents == SyncPlanEntry.Contents(items: 1, bytes: 0, excluded: 1))
        #expect(kept.plan.counts == SyncPlan.Counts(conflict: 1))
        // In the source it is only left out.
        #expect(try await result(from: aFolder, to: aFile).rows == ["a: typeMismatch \(copy)"])

        await aFolder.tree.deny(path("a", "b"))
        for (source, destination) in [(aFile, aFolder), (aFolder, aFile)] {
            let unreadable = try await result(from: source, to: destination)
            #expect(unreadable.rows == ["a: unreadable skip !"])
            #expect(unreadable.plan.counts == SyncPlan.Counts(error: 1))
        }
    }

    // MARK: - Links

    @Test("A link on one side only", arguments: directions, [true, false])
    func linkOnOneSide(direction: Direction, hasLinks: Bool) async throws {
        let isToRight = direction == .leftToRight
        let (sourceOnly, destinationOnly) = isToRight ? ("leftOnly", "rightOnly") : ("rightOnly", "leftOnly")
        let copy = isToRight ? "copyToRight" : "copyToLeft"
        let source = try await Side([link("a", to: "missing")])
        var destination = try await Side()
        destination.capabilities.symlinks = hasLinks
        for mode in Self.modes {
            let result = try await plan(from: source, to: destination, mode, direction)
            #expect(result.rows == ["a: \(sourceOnly) " + (hasLinks ? copy : "skip linksUnsupported")])
            #expect(result.plan.counts == SyncPlan.Counts(copy: hasLinks ? 1 : 0))
        }
        // One that points to a folder is deleted itself, and never followed.
        let extra = try await Side([link("a", to: "b"), folder("b", [file("x")])])
        #expect(
            Set(try await plan(from: Side([folder("b", [file("x")])]), to: extra, direction: direction).rows)
                == [
                    "b: identical skip", "a: \(destinationOnly) \(isToRight ? "deleteRight" : "deleteLeft")",
                    "b/x: identical skip",
                ])
    }

    @Test("A link opposite a file", arguments: directions)
    func linkAndFile(direction: Direction) async throws {
        let copy = direction == .leftToRight ? "copyToRight" : "copyToLeft"
        let aFile = try await Side([file("a", size: 3)])
        var aLink = try await Side([link("a", to: "b")])
        for (source, destination) in [(aFile, aLink), (aLink, aFile)] {
            for mode in [Mode.oneWay, .twoWay] {
                #expect(
                    try await plan(from: source, to: destination, mode, direction).rows == ["a: typeMismatch skip !"])
            }
            #expect(
                try await plan(from: source, to: destination, direction: direction).rows == ["a: typeMismatch \(copy)"])
        }
        var withoutLinks = aFile
        withoutLinks.capabilities.symlinks = false
        #expect(
            try await plan(from: aLink, to: withoutLinks, direction: direction).rows
                == ["a: typeMismatch skip linksUnsupported"])

        // The listing does not give the target, but `stat` does.
        aLink.listed = { _, entries in entries.map { $0.with() } }
        let asked = try await plan(from: aLink, to: aFile, direction: direction)
        #expect(asked.rows == ["a: typeMismatch \(copy)"])
        #expect((direction == .leftToRight ? asked.entries[0].left : asked.entries[0].right)?.symlinkTarget == "b")
        // Nor does that: the file would be deleted and the link could not be made.
        aLink.described = { _, entry in entry.with() }
        #expect(
            try await plan(from: aLink, to: aFile, direction: direction).rows
                == ["a: typeMismatch skip linkTargetUnknown !"])
    }

    // MARK: - Doubt

    @Test("Mirror does nothing to what it could not read or tell apart", arguments: directions)
    func nothingIsDeletedInDoubt(direction: Direction) async throws {
        let tree = [folder("a", [file("x")]), folder("b", [file("y")])]
        for deniesSource in [true, false] {
            let (source, destination) = (
                try await Side(tree), try await Side(tree + [folder("c", [file(".DS_Store"), folder("d"), file("z")])])
            )
            await (deniesSource ? source : destination).tree.deny(path("a"))
            // Neither what is left out nor what could be read of it makes it more than one entry.
            await destination.tree.deny(path("c", "d"))
            let result = try await plan(
                from: source, to: destination, direction: direction, exclude: Exclusions.defaultPatterns)
            #expect(
                Set(result.rows) == [
                    "a: unreadable skip !", "b: identical skip", "b/y: identical skip", "c: unreadable skip !",
                ])
        }

        // A name that leads out of the folder ends the listing of the source in the middle.
        var broken = try await Side(tree)
        broken.listed = { directory, entries in
            guard directory == path("a") else { return entries }
            return [Entry(name: FileName(raw: Data("..".utf8)), kind: .file, isHidden: false, backendSpecific: [:])]
        }
        #expect(
            try await plan(from: broken, to: Side(tree), direction: direction).rows
                == ["a: unreadable skip !", "b: identical skip", "b/y: identical skip"])

        var ignoringCase = try await Side([file("README"), file("e\u{301}")])
        ignoringCase.capabilities.caseSensitive = false
        let collisions = try await plan(
            from: ignoringCase, to: Side([file("ReadMe"), file("\u{E9}"), file("e\u{301}")]), direction: direction)
        #expect(collisions.entries.count == 3)
        #expect(collisions.entries.allSatisfy { $0.difference == .caseCollision && $0.action == .skip })
        #expect(collisions.plan.counts == SyncPlan.Counts(conflict: 3))
    }

    @Test("A missing time is unclear: Mirror copies, and the other modes ask", arguments: directions)
    func missingTime(direction: Direction) async throws {
        let copy = direction == .leftToRight ? "copyToRight" : "copyToLeft"
        let side = try await Side([file("a")])
        var untimed = side
        untimed.listed = { _, entries in entries.map { $0.with(size: $0.size) } }
        for (source, destination) in [(side, untimed), (untimed, side)] {
            #expect(
                try await plan(from: source, to: destination, direction: direction).rows
                    == ["a: differentUndetermined \(copy) orderUnclear"])
            for mode in [Mode.oneWay, .twoWay] {
                #expect(
                    try await plan(from: source, to: destination, mode, direction).rows
                        == ["a: differentUndetermined skip orderUnclear !"])
            }
        }
    }

    // MARK: - Names in another encoding

    /// `é` in Latin-1.
    private static let latin1 = FileName(raw: Data([0xE9]), display: "é")

    @Test("Mirror does not delete a name that could be the source's own in another encoding", arguments: directions)
    func otherEncoding(direction: Direction) async throws {
        let isToRight = direction == .leftToRight
        let (sourceOnly, destinationOnly) = isToRight ? ("leftOnly", "rightOnly") : ("rightOnly", "leftOnly")
        let (copy, delete) = isToRight ? ("copyToRight", "deleteRight") : ("copyToLeft", "deleteLeft")
        // An excluded item inside must not split them: what is in it could be the source's own as well.
        let children = [file(".DS_Store"), file("x")]
        let latin1 = [TreeNode(name: Self.latin1, content: .directory(children)), file("plain")]
        let utf8 = [folder("é", children), file("ascii")]
        for (source, destination) in [(latin1, utf8), (utf8, latin1)] {
            let plain = destination == utf8 ? "ascii" : "plain"
            let new = destination == utf8 ? "plain" : "ascii"
            let result = try await plan(
                from: Side(source), to: Side(destination), direction: direction, exclude: Exclusions.defaultPatterns)
            #expect(
                Set(result.rows) == [
                    "é: \(sourceOnly) \(copy)", "é: \(destinationOnly) skip nameEncoding !",
                    "\(new): \(sourceOnly) \(copy)", "\(plain): \(destinationOnly) \(delete)",
                ])
            #expect(result.entries.count == 4)
            #expect(result.plan.counts == SyncPlan.Counts(copy: 3, delete: 1, conflict: 1, bytesToCopy: 2))
        }
    }

    @Test("The source's name in another encoding counts although it is excluded, and other names are deleted")
    func otherEncodingExcluded() async throws {
        var left = try await Side([TreeNode(name: Self.latin1, content: .file(size: 1, seed: 1), modified: time(noon))])
        let right = try await Side([file("é")])
        left.listed = { _, entries in entries.map { $0.with(size: 1, isHidden: true) } }
        #expect(
            try await compare(left, right, .mirror, includeHidden: false).rows
                == ["é: rightOnly skip nameEncoding !"])
        // All names of the source are UTF-8, so there is no doubt.
        #expect(try await compare(Side([file("ü")]), right, .mirror).plan.counts.delete == 1)
    }

    // MARK: - Refined times

    /// A side with the file `a`, whose listing has a coarse time.
    private func coarse(_ listed: Timestamp, stat: Int64) async throws -> Side {
        var side = try await Side([file("a", time(noon + stat))])
        side.listed = { _, entries in entries.map { $0.with(size: $0.size, modified: listed) } }
        return side
    }

    @Test(
        "A coarse time that hides a change is asked for again",
        arguments: [time(noon, .minute), time(noon - 3_000, .day)])
    func refinedTimes(listed: Timestamp) async throws {
        let left = try await Side([file("a", time(noon + 40))])
        let right = try await coarse(listed, stat: 10)
        for mode in Self.modes {
            let result = try await compare(left, right, mode)
            #expect(result.rows == ["a: leftNewer copyToRight"])
            // The plan holds what was compared.
            #expect(result.entries[0].right?.modified?.seconds == noon + 10)
        }
        #expect(right.asked.values == Array(repeating: path("a"), count: 3))
        #expect(left.asked.values.isEmpty)

        let same = try await compare(left, try await coarse(listed, stat: 40))
        #expect(same.rows == ["a: identical skip"])
        // Both are coarse.
        let opposite = try await coarse(time(noon + 50, .minute), stat: 100)
        let both = try await coarse(listed, stat: 10)
        #expect(try await compare(opposite, both).rows == ["a: leftNewer copyToRight"])
        #expect(opposite.asked.values == [path("a")] && both.asked.values == [path("a")])
    }

    /// FTP without `MFMT` but with `MDTM`: the listing has minutes and no zone.
    @Test("An upload whose listing has no zone is settled by its precise time", arguments: [Mode.oneWay, .mirror])
    func refinedZone(mode: Mode) async throws {
        let left = try await Side([file("a")])
        func rows(stat: Int64) async throws -> [String] {
            var right = try await coarse(time(noon + 5 * 3_600 + 600, .minute, zoneKnown: false), stat: stat)
            right.capabilities.setModified = false
            right.capabilities.setModifiedOnWrite = false
            let rows = try await compare(left, right, mode).rows
            #expect(right.asked.values == [path("a")])
            return rows
        }
        #expect(try await rows(stat: 600) == ["a: identical skip"])
        // The source has changed since.
        #expect(try await rows(stat: -600) == ["a: leftNewer copyToRight"])
    }

    @Test("A time that is no more precise changes nothing, and one that cannot be had is an error")
    func unrefinedTimes() async throws {
        let left = try await Side([file("a", time(noon + 40))])
        var right = try await coarse(time(noon, .minute), stat: 10)
        right.described = { _, entry in entry.with(size: 9, modified: time(noon - 60, .minute)) }
        let result = try await compare(left, right, .mirror)
        #expect(result.rows == ["a: identical skip"])
        #expect(result.entries[0].right?.size == 1)
        right.described = { path, _ in throw VFSError.permissionDenied(path) }
        #expect(try await compare(left, right, .mirror).rows == ["a: unreadable skip !"])
    }

    @Test("Times are not asked for when they decide nothing")
    func neededTimes() async throws {
        let left = try await Side([file("a", time(noon + 40))])
        let right = try await coarse(time(noon, .minute), stat: 10)
        _ = try await compare(left, right, by: .sizeOnly)
        _ = try await compare(left, right, by: .checksum)
        _ = try await compare(Side([file("a", size: 2, time(noon + 40))]), right)
        // Another minute is a change already.
        _ = try await compare(Side([file("a", time(noon + 90))]), right)
        // Nor when whole hours are taken for the zone.
        let zoneless = try await coarse(time(noon + 3_600, .minute, zoneKnown: false), stat: 10)
        #expect(try await compare(Side([file("a")]), zoneless).rows == ["a: identical skip"])
        #expect(right.asked.values.isEmpty && zoneless.asked.values.isEmpty)
    }
}

extension Unit_Sync_EdgeCases {
    /// Mirror, with the direction by name.
    private func plan(
        from source: Side, to destination: Side, direction: Direction, exclude: [String] = [],
        includeHidden: Bool = true
    ) async throws -> TreeComparison.Result {
        try await plan(
            from: source, to: destination, .mirror, direction, exclude: exclude, includeHidden: includeHidden)
    }
}

extension TreeComparison.Result {
    /// Path, difference, action and reason of each entry, and `!` for a conflict.
    fileprivate var rows: [String] {
        entries.map { entry in
            let path = entry.relativePath.map(\.display).joined(separator: "/")
            let fields = [entry.difference.rawValue, entry.action.rawValue, entry.reason, entry.isConflict ? "!" : ""]
            return path + ": " + fields.filter { !$0.isEmpty }.joined(separator: " ")
        }
    }
}
