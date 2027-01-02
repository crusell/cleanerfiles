import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SyncEngine
@testable import TransferEngine

private let changed = [SkipReason.changedSinceComparison.rawValue]
private let appeared = [SkipReason.excludedItemAppeared.rawValue]
private let refused = [SkipReason.overrideRefused.rawValue]
private let later = time(noon + 3600)

private typealias Held = SyncedSide.Held

/// What `file` puts there.
private func bytes(_ size: Int, seed: UInt64) -> Held { .file(SeededContent(seed: seed).bytes(at: 0, count: size)) }

/// An entry of a plan that was not compared.
private func planned(
    _ index: Int, _ name: String, _ left: Entry.Kind?, _ right: Entry.Kind?,
    _ difference: SyncPlanEntry.Difference, _ action: SyncPlanEntry.Action = .skip,
    _ reason: PlanReason? = nil, contents: SyncPlanEntry.Contents? = nil, rightPath: [FileName]? = nil,
    error: VFSError? = nil
) -> SyncPlanEntry {
    let name = FileName(raw: Data(name.utf8))
    let entry = { (kind: Entry.Kind) in
        Entry(
            name: name, kind: kind, size: kind == .file ? 7 : nil, modified: time(noon),
            symlinkTarget: kind == .symlink ? "target" : nil, isHidden: false, backendSpecific: [:])
    }
    return SyncPlanEntry(
        index: index, relativePath: [name], rightPath: rightPath, kind: left ?? right ?? .other,
        left: left.map(entry), right: right.map(entry), contents: contents, difference: difference, action: action,
        reason: reason?.rawValue ?? "", error: error, isConflict: false)
}

/// The items that `SyncExecution` makes of a plan.
@Suite(.tags(.unit))
struct Unit_Sync_ExecutionPlan {
    private let server = FileSystemID.connection(UUID())

    private func job(
        _ entries: [SyncPlanEntry], _ overrides: [SyncOverride] = [], trashes: Bool = true, plan id: SyncPlanID? = nil
    ) throws -> (spec: JobSpec, items: [PlannedItem]) {
        let sync = SyncSpec(
            left: Location(fileSystem: .local, path: path("left")),
            right: Location(fileSystem: server, path: path("right")), mode: .mirror, trashLocalDeletions: trashes,
            preserveModified: false)
        let plan = SyncPlan(
            id: UUID(), spec: sync, createdAt: Date(timeIntervalSince1970: 0), reconnectedDuringCompare: false,
            counts: SyncPlan.Counts())
        var spec = JobSpec(operation: .syncExecution(plan: id ?? plan.id, overrides: overrides))
        spec.conflictPolicy = .overwrite
        spec.preserveModified = true
        return try SyncExecution.job(for: plan, entries: entries, spec: spec)
    }

    @Test func foldersComeFirstAndDeletionsLast() throws {
        let contents = SyncPlanEntry.Contents(items: 1, bytes: 2)
        let job = try job([
            planned(0, "gone", nil, .file, .rightOnly, .deleteRight),
            planned(1, "file", .file, nil, .leftOnly, .copyToRight),
            planned(2, "same", .file, .file, .identical),
            planned(3, "folder", .directory, nil, .leftOnly, .copyToRight, contents: contents),
            planned(4, "link", .symlink, nil, .leftOnly, .skip, .linksUnsupported),
            planned(5, "old", .file, nil, .leftOnly, .deleteLeft),
        ])
        #expect(job.spec.conflictPolicy == .skip)
        #expect(!job.spec.preserveModified)
        #expect(job.items.map(\.action) == [.copy, .copy, .delete, .trash])
        #expect(job.items.map(\.kind) == [.directory, .file, .file, .file])
        #expect(
            job.items.map(\.source?.path) == [
                path("left", "folder"), path("left", "file"), path("right", "gone"), path("left", "old"),
            ])
        #expect(job.items.map(\.destination?.path) == [path("right", "folder"), path("right", "file"), nil, nil])
        #expect(
            job.items.map(\.expectation?.counterpart?.path) == [nil, nil, path("left", "gone"), path("right", "old")])
        #expect(job.items.map(\.size) == [0, 7, 0, 0])
        #expect(job.items[0].expectation?.source.contents == contents)
        #expect(job.items.allSatisfy { $0.skipReason == nil && $0.expectation?.other == nil })
    }

    @Test func onlyLocalDeletionsGoToTheTrashAndOnlyIfThatIsSet() throws {
        let entries = [
            planned(0, "a", .file, nil, .leftOnly, .deleteLeft), planned(1, "b", nil, .file, .rightOnly, .deleteRight),
        ]
        #expect(try job(entries).items.map(\.action) == [.trash, .delete])
        #expect(try job(entries, trashes: false).items.map(\.action) == [.delete, .delete])
    }

    @Test func theRightSideHasItsOwnSpelling() throws {
        let other = FileName(raw: Data("other".utf8))
        let items = try job([
            planned(0, "a", .file, .file, .leftNewer, .copyToRight, rightPath: [other]),
            planned(1, "b", nil, .file, .rightOnly, .deleteRight, rightPath: [other]),
        ]).items
        #expect(items.map(\.source?.path) == [path("left", "a"), path("right", "other")])
        #expect(items[0].destination?.path == path("right", "other"))
        #expect(items[1].expectation?.counterpart?.path == path("left", "b"))
    }

    @Test func aWrongPlanOrOverrideIsNoJob() throws {
        let entries = [planned(0, "a", .file, nil, .leftOnly, .copyToRight)]
        let skip = SyncOverride(entryIndex: 0, action: .skip)
        let unsupported = VFSError.unsupported(operation: "syncExecution")
        #expect(try job(entries, [skip]).items.isEmpty)
        #expect(throws: unsupported) { try job(entries, plan: UUID()) }
        #expect(throws: unsupported) { try job(entries, [skip, skip]) }
        #expect(throws: unsupported) { try job(entries, [SyncOverride(entryIndex: 1, action: .skip)]) }
    }

    /// Each with an action that it must not get.
    private static let refusals: [(SyncPlanEntry, SyncPlanEntry.Action)] = {
        let nothing = SyncPlanEntry.Contents()
        let excluded = SyncPlanEntry.Contents(items: 1, excluded: 1)
        return [
            (planned(0, "unreadable", .file, .file, .unreadable, error: .permissionDenied(.root)), .copyToRight),
            (planned(0, "unreadable", .file, nil, .unreadable, error: .permissionDenied(.root)), .deleteLeft),
            (
                planned(0, "kept", nil, .directory, .rightOnly, .skip, .containsExcluded, contents: nothing),
                .deleteRight
            ),
            (
                planned(0, "kept", .file, .directory, .typeMismatch, .skip, .containsExcluded, contents: nothing),
                .copyToRight
            ),
            (planned(0, "encoding", nil, .file, .rightOnly, .skip, .nameEncoding), .deleteRight),
            (planned(0, "one-way", nil, .directory, .rightOnly, contents: excluded), .deleteRight),
            (planned(0, "two-way", .file, .directory, .typeMismatch, contents: excluded), .copyToRight),
            (planned(0, "unknown", nil, .directory, .rightOnly), .deleteRight),
            (planned(0, "unknown", .file, .directory, .typeMismatch), .copyToRight),
            (planned(0, "both", .directory, .directory, .identical), .copyToRight),
            (planned(0, "both", .directory, .directory, .identical), .deleteLeft),
            (planned(0, "link", .symlink, nil, .leftOnly, .skip, .linksUnsupported), .copyToRight),
            (planned(0, "link", .symlink, .file, .typeMismatch, .skip, .linkTargetUnknown), .copyToRight),
            (planned(0, "device", .other, nil, .leftOnly, .skip, .notCopyable), .copyToRight),
            (planned(0, "device", .other, nil, .leftOnly), .copyToRight),
            (planned(0, "missing", .file, nil, .leftOnly, .copyToRight), .copyToLeft),
            (planned(0, "missing", .file, nil, .leftOnly, .copyToRight), .deleteRight),
        ]
    }()

    @Test(arguments: refusals.indices) func anOverrideThatCouldLoseSomethingIsRefused(_ index: Int) throws {
        let (entry, action) = Self.refusals[index]
        let items = try job([entry], [SyncOverride(entryIndex: 0, action: action)]).items
        #expect(items.count == 1)
        #expect(items.first?.skipReason == SkipReason.overrideRefused.rawValue)
        #expect(items.first?.expectation == nil)
        #expect(try job([entry], [SyncOverride(entryIndex: 0, action: .skip)]).items.isEmpty)
    }

    @Test func whatLosesNothingIsAllowed() throws {
        let contents = SyncPlanEntry.Contents(items: 1, excluded: 1)
        let entries = [
            // The excluded item is only not copied.
            planned(0, "folder", nil, .directory, .rightOnly, .skip, .containsExcluded, contents: contents),
            planned(1, "file", .file, .file, .rightNewer, .skip, .destinationNewer),
            planned(2, "link", .symlink, nil, .leftOnly, .skip, .linksUnsupported),
            planned(3, "encoding", nil, .file, .rightOnly, .skip, .nameEncoding),
        ]
        let items = try job(
            entries,
            [
                SyncOverride(entryIndex: 0, action: .copyToLeft), SyncOverride(entryIndex: 1, action: .copyToRight),
                SyncOverride(entryIndex: 2, action: .deleteLeft), SyncOverride(entryIndex: 3, action: .copyToLeft),
            ]
        ).items
        #expect(items.count == 4)
        #expect(items.allSatisfy { $0.skipReason == nil && $0.expectation != nil })
    }

    /// Two looks at one item of one side.
    @Test func whatCountsAsUnchanged() {
        func look(_ size: UInt64? = 5, _ modified: Timestamp? = time(noon), _ etag: String? = nil)
            -> EngineProtocol.Snapshot
        {
            EngineProtocol.Snapshot(size: size, modified: modified, etag: etag)
        }
        func precise(_ nanoseconds: Int32) -> Timestamp {
            Timestamp(seconds: noon, nanoseconds: nanoseconds, precision: .nanosecond, zoneKnown: true)
        }
        #expect(look().isSame(as: look()))
        #expect(!look().isSame(as: look(6)))
        #expect(!look().isSame(as: look(5, time(noon + 1))))
        #expect(look(5, precise(7)).isSame(as: look()))
        #expect(!look(5, precise(7)).isSame(as: look(5, precise(8))))
        #expect(look(5, time(noon, .minute)).isSame(as: look(5, time(noon + 59))))
        #expect(!look(5, time(noon, .minute)).isSame(as: look(5, time(noon + 61))))
        #expect(look(5, time(noon, zoneKnown: false)).isSame(as: look(5, time(noon + 2))))
        // The listing of an FTP server is in a zone that nobody knows, and `MDTM` is in UTC.
        for hours in [-14, -5.5, 1, 2, 14] {
            let listed = time(noon + Int64(hours * 3_600), .minute, zoneKnown: false)
            #expect(look(5, listed).isSame(as: look(5, time(noon + 59))))
            #expect(look(5, time(noon + 59)).isSame(as: look(5, listed)))
            #expect(!look(5, listed).isSame(as: look(5, time(noon + 600))))
            #expect(!look(5, listed).isSame(as: look(6, time(noon + 59))))
        }
        #expect(!look(5, time(noon + 15 * 3_600, .minute, zoneKnown: false)).isSame(as: look()))
        let day = time(noon, .day, zoneKnown: false)
        #expect(look(5, day).isSame(as: look(5, time(noon + 37 * 3_600))))
        #expect(!look(5, day).isSame(as: look(5, time(noon + 39 * 3_600))))
        // Two listings are in the same zone, whichever it is.
        let first = time(noon, .minute, zoneKnown: false)
        #expect(!look(5, first).isSame(as: look(5, time(noon + 3_600, .minute, zoneKnown: false))))
        #expect(!look(5, time(noon), "\"a\"").isSame(as: look(5, time(noon), "\"b\"")))
        #expect(look(5, time(noon), "W/\"a\"").isSame(as: look(5, time(noon), "\"a\"")))
        // What only one of them has.
        #expect(look(5, nil).isSame(as: look()))
        #expect(look(nil).isSame(as: look()))
        #expect(!look(nil, nil).isSame(as: look()))
    }

    @Test func theListerLeavesOutWhatTheComparisonDoes() throws {
        let sync = SyncSpec(
            left: Location(fileSystem: .local, path: path("a")),
            right: Location(fileSystem: .local, path: path("a", "b")),
            exclude: ["sub/x"])
        let filter = try #require(SyncPerformer().exclusions(of: sync))
        let entry = Entry(
            name: FileName(raw: Data("x".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
        #expect(filter(entry, Location(fileSystem: .local, path: path("a", "sub"))))
        #expect(filter(entry, Location(fileSystem: .local, path: path("a", "b", "sub"))))
        #expect(!filter(entry, Location(fileSystem: .local, path: path("a", "c", "sub"))))
        #expect(filter(entry, Location(fileSystem: .local, path: path("z"))))
        #expect(filter(entry, Location(fileSystem: server, path: path("a"))))
    }
}

/// Plans that are really carried out, by a queue with a journal, between two trees in memory.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Sync_Execution {
    @Test(arguments: [SyncSpec.Mode.oneWay, .mirror, .twoWay])
    func comparingAgainFindsNothingToDo(_ mode: SyncSpec.Mode) async throws {
        await TreeBuilder.checkProperty(seeds: 0..<12) { seed, tree in
            let sides = try await Synced(tree, TreeBuilder.random(seed: seed + 1000), mode)
            let plan = try await sides.compared()
            let outcome = try await sides.execute(plan)
            let again = try await sides.compared()
            // Only Mirror makes both the same.
            let (left, right) = (try await sides.left.held(), try await sides.right.held())
            return outcome.undone.isEmpty && outcome.skipped.isEmpty && again.actions.isEmpty
                && (mode != .mirror || left == right)
        }
    }

    @Test func aPlanThatIsExecutedTwiceChangesNothingMore() async throws {
        let sides = try await Synced(
            [file("new"), file("update", size: 5, seed: 2, later), folder("folder", [file("x")]), file("kind")],
            [file("update", size: 5), file("gone"), folder("old", [file("y")]), folder("kind", [file("z")])])
        let plan = try await sides.compared()
        #expect(try await sides.execute(plan).skipped.isEmpty)
        let once = try await sides.right.held()
        #expect(once == (try await sides.left.held()))
        let second = try await sides.execute(plan)
        #expect(second.undone.isEmpty)
        #expect(Set(second.skipped.values) == [changed])
        #expect(second.skipped.count == plan.actions.count)
        #expect(try await sides.right.held() == once)
        #expect(try await sides.left.held() == once)
    }

    /// The plan is the dry run: to compare, and to make the items of a job of it. There is no other.
    @Test func aDryRunChangesNothing() async throws {
        var left = try await Side([file("new"), folder("folder", [file("x")]), file("kind")])
        var right = try await Side([file("gone"), folder("kind", [file("z")])])
        left.isWritable = true
        right.isWritable = true
        let result = try await compare(left, right, .mirror)
        let job = try SyncExecution.job(
            for: result.plan, entries: result.entries,
            spec: JobSpec(operation: .syncExecution(plan: result.plan.id, overrides: [])))
        #expect(job.items.count == 4)
        #expect(left.changed.values.isEmpty)
        #expect(right.changed.values.isEmpty)
    }

    // MARK: One item has changed

    enum Change: CaseIterable, Sendable {
        case sourceEdited, sourceReplacedAtTheSameSize, sourceGone, destinationEdited, destinationGone
    }

    @Test(arguments: Change.allCases)
    func anItemThatIsNotAsItWasComparedIsSkipped(_ change: Change) async throws {
        let sides = try await Synced(
            [file("x", size: 5, seed: 2, later), file("new")], [file("x", size: 5), file("gone")])
        let plan = try await sides.compared()
        switch change {
        case .sourceEdited: try await sides.left.put(file("x", size: 6, seed: 3, later))
        case .sourceReplacedAtTheSameSize: try await sides.left.put(file("x", size: 5, seed: 3, time(noon + 3601)))
        case .sourceGone: try await sides.left.delete("x")
        case .destinationEdited: try await sides.right.put(file("x", size: 5, seed: 3, time(noon + 1)))
        case .destinationGone: try await sides.right.delete("x")
        }
        var expected = try await sides.right.held()
        let outcome = try await sides.execute(plan)
        #expect(outcome.skipped == ["x": changed])
        #expect(outcome.undone.isEmpty)
        expected["new"] = bytes(1, seed: 1)
        expected["gone"] = nil
        #expect(try await sides.right.held() == expected)
    }

    @Test(arguments: [file("x", size: 9, seed: 9), folder("x", [file("inside")]), link("x", to: "there")])
    func whatHasAppearedAtTheDestinationStays(_ node: TreeNode) async throws {
        for source in [file("x"), folder("x", [file("y")]), link("x", to: "here")] {
            let sides = try await Synced([source, file("new")], [file("gone")])
            let plan = try await sides.compared()
            try await sides.right.put(node)
            var expected = try await sides.right.held()
            let outcome = try await sides.execute(plan)
            #expect(outcome.skipped == ["x": changed])
            expected["new"] = bytes(1, seed: 1)
            expected["gone"] = nil
            #expect(try await sides.right.held() == expected)
        }
    }

    @Test(arguments: [file("gone"), folder("gone", [file("a"), folder("b")])])
    func aDeletionIsSkippedIfAnythingHasChanged(_ node: TreeNode) async throws {
        enum Change: CaseIterable { case counterpartAppeared, edited, otherKind, gone }
        for change in Change.allCases {
            let sides = try await Synced([file("new")], [node, file("other")])
            let plan = try await sides.compared()
            #expect(plan.actions["gone"] == .deleteRight)
            switch change {
            case .counterpartAppeared: try await sides.left.put(node)
            case .edited where node == file("gone"): try await sides.right.put(file("gone", size: 1, seed: 2, later))
            case .edited: try await sides.right.put(file("a", size: 1, seed: 2, later), in: "gone")
            case .otherKind: try await sides.right.put(link("gone", to: "there"))
            case .gone: try await sides.right.delete("gone")
            }
            var expected = try await sides.right.held()
            let outcome = try await sides.execute(plan)
            #expect(outcome.skipped == ["gone": changed])
            #expect(outcome.undone.isEmpty)
            expected["new"] = bytes(1, seed: 1)
            expected["other"] = nil
            #expect(try await sides.right.held() == expected)
        }
    }

    @Test func aFileThatCannotBeLookedAtFailsAndIsNotDeleted() async throws {
        let sides = try await Synced([file("new")], [file("gone"), file("other")])
        let plan = try await sides.compared()
        sides.left.hooks.on(.before, .stat("gone")) { throw VFSError.permissionDenied(.root) }
        let outcome = try await sides.execute(plan)
        #expect(outcome.undone == ["gone"])
        #expect(outcome.item("gone")?.state == .failed)
        #expect(Set(try await sides.right.held().keys) == ["gone", "new"])
    }

    @Test func deletionsWaitForAllCopies() async throws {
        let sides = try await Synced(
            [file("a", size: 300_000), folder("f", [file("x"), folder("g", [file("y")])])], [file("gone"), file("old")])
        let plan = try await sides.compared()
        #expect(try await sides.execute(plan).skipped.isEmpty)
        let calls = sides.right.hooks.calls.values
        let firstRemoval = try #require(calls.firstIndex { $0 == .remove("gone") || $0 == .remove("old") })
        #expect(!calls[firstRemoval...].contains { if case .openWrite = $0 { true } else { false } })
        #expect(!calls[firstRemoval...].contains { if case .rename = $0 { true } else { false } })
    }

    // MARK: Which one wins

    @Test func inTwoWayTheNewerOneWins() async throws {
        let sides = try await Synced(
            [file("a", size: 3, seed: 2, later), file("b", size: 4, seed: 3)],
            [file("a", size: 5), file("b", size: 6, seed: 4, later)], .twoWay)
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        let expected = ["a": bytes(3, seed: 2), "b": bytes(6, seed: 4)]
        #expect(try await sides.left.held() == expected)
        #expect(try await sides.right.held() == expected)
    }

    @Test func inMirrorTheSourceWins() async throws {
        let sides = try await Synced([file("a", size: 3, seed: 2)], [file("a", size: 5, later)])
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.right.held() == ["a": bytes(3, seed: 2)])
    }

    @Test(arguments: [-7, 7]) func aWrongClockDeletesNothing(_ hours: Int) async throws {
        let wrong = time(noon + Int64(hours) * 3600)
        for mode in [SyncSpec.Mode.oneWay, .twoWay] {
            let sides = try await Synced(
                [file("a", size: 3), file("l"), folder("f", [file("x")])],
                [file("a", size: 4, seed: 2, wrong), file("r", wrong), folder("g", [file("y", wrong)])], mode)
            let plan = try await sides.compared()
            #expect(plan.plan.counts.delete == 0)
            let names = Set(try await sides.left.held().keys).union(try await sides.right.held().keys)
            _ = try await sides.execute(plan)
            #expect(Set(try await sides.right.held().keys) == names)
            #expect(sides.left.hooks.calls.values.allSatisfy { !$0.isRemoval })
            #expect(sides.right.hooks.calls.values.allSatisfy { !$0.isRemoval })
        }
    }

    /// Mirror deletes what only the destination has, whatever the clocks say, and never what both have.
    @Test(arguments: [-7, 0, 7]) func aWrongClockAddsNoDeletionToAMirror(_ hours: Int) async throws {
        let wrong = time(noon + Int64(hours) * 3600)
        let sides = try await Synced(
            [file("a", size: 3), file("same"), folder("f", [file("x")])],
            [
                file("a", size: 4, seed: 2, wrong), file("same", wrong),
                folder("f", [file("x", wrong), file("y", wrong)]),
                file("r", wrong), file("touched", wrong),
            ])
        let plan = try await sides.compared()
        #expect(plan.actions.filter { $0.value == .deleteRight }.keys.sorted() == ["f/y", "r", "touched"])
        // By the same wrong clock.
        try await sides.right.put(file("touched", time(wrong.seconds + 60)))
        let outcome = try await sides.execute(plan)
        #expect(outcome.skipped == ["touched": changed])
        #expect(outcome.undone.isEmpty)
        #expect(Set(try await sides.right.held().keys) == ["a", "same", "f", "f/x", "touched"])
        #expect(try await sides.right.held()["a"] == bytes(3, seed: 1))
        #expect(sides.left.hooks.calls.values.allSatisfy { !$0.isRemoval })
    }

    // MARK: The Trash

    @Test(arguments: [true, false]) func localDeletionsGoToTheTrash(_ trashes: Bool) async throws {
        let sides = try await Synced(
            [file("gone"), folder("old", [file("x")]), file("kind")], [file("new"), folder("kind", [file("y")])],
            .mirror, .rightToLeft, trashes: trashes)
        let outcome = try await sides.execute(sides.compared())
        #expect(outcome.skipped.isEmpty)
        #expect(outcome.undone.isEmpty)
        #expect(try await sides.left.held() == (try await sides.right.held()))
        #expect(try await sides.left.trashed() == (trashes ? ["gone", "old", "old/x", "kind"] : []))
        let calls = sides.left.hooks.calls.values
        #expect(calls.contains(.trash("gone")) == trashes)
        #expect(calls.contains(.remove("gone")) != trashes)
    }

    @Test func aTrashThatFailsDeletesNothing() async throws {
        let sides = try await Synced(
            [file("gone"), folder("old", [file("x")]), file("kind")], [file("new"), folder("kind", [file("y")])],
            .mirror, .rightToLeft)
        let plan = try await sides.compared()
        for name in ["gone", "old", "kind"] {
            sides.left.hooks.on(.before, .trash(name)) { throw VFSError.permissionDenied(.root) }
        }
        let outcome = try await sides.execute(plan)
        #expect(Set(outcome.undone) == ["gone", "old", "kind"])
        #expect(Set(try await sides.left.held().keys) == ["gone", "old", "old/x", "kind", "new"])
        #expect(sides.left.hooks.calls.values.allSatisfy { !$0.isPermanentRemoval })
    }

    /// The app has said that it goes to the Trash, because the synced folder has one.
    @Test(arguments: [true, false]) func whatIsOnAnotherDiskWithoutATrashIsNotDeletedForGood(
        _ trashes: Bool
    ) async throws {
        var sides = try await Synced(
            [folder("disk", [file("gone"), file("kind")]), file("old")],
            [folder("disk", [folder("kind", [file("y")])])], .mirror, .rightToLeft, trashes: trashes)
        sides.left.diskWithoutTrash = "disk"
        let outcome = try await sides.execute(sides.compared())
        let noTrash = [SkipReason.noTrash.rawValue]
        #expect(outcome.skipped == (trashes ? ["disk/gone": noTrash, "disk/kind": noTrash] : [:]))
        let held = try await sides.left.held()
        #expect((held["disk/gone"] != nil) == trashes)
        #expect((held["disk/kind"] == .folder) != trashes)
        #expect(held["old"] == nil)
        #expect(sides.left.hooks.calls.values.contains { $0.isPermanentRemoval } != trashes)
    }

    @Test func withoutATrashALocalDeletionIsForGood() async throws {
        let sides = try await Synced(
            [folder("old", [file("x")])], [], .mirror, .rightToLeft, leftCapabilities: Synced.server)
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.left.held().isEmpty)
    }

    // MARK: No question

    @Test func aFolderThatTakesTheNameAfterTheLookIsNotTouched() async throws {
        let sides = try await Synced(
            [file("x", size: 5, seed: 2, later), file("new")], [file("x", size: 5), file("gone")])
        let plan = try await sides.compared()
        // The second look is that of the copy itself.
        sides.right.hooks.on(.before, .stat("x"), number: 2) {
            try await sides.right.put(folder("x", [file("inside")]))
        }
        let outcome = try await sides.execute(plan)
        #expect(outcome.skipped == ["x": changed])
        #expect(Set(try await sides.right.held().keys) == ["x", "x/inside", "new"])
    }

    @Test func aFileThatTakesTheNameAfterTheLookIsNotReplaced() async throws {
        let sides = try await Synced([file("x"), file("new")], [file("gone")])
        let plan = try await sides.compared()
        sides.right.hooks.on(.before, .stat("x"), number: 2) { try await sides.right.put(file("x", size: 9, seed: 9)) }
        #expect(try await sides.execute(plan).skipped == ["x": changed])
        #expect(try await sides.right.held() == ["x": bytes(9, seed: 9), "new": bytes(1, seed: 1)])
    }

    /// On a server that takes them for one name.
    @Test func aSiblingThatDiffersOnlyInCaseIsSkipped() async throws {
        var capabilities = Synced.server
        capabilities.caseSensitive = false
        let sides = try await Synced(
            [folder("f", [file("Name", size: 2), file("name", size: 3)]), file("new")], [file("gone")],
            rightCapabilities: capabilities)
        let outcome = try await sides.execute(sides.compared())
        #expect(outcome.skipped.values.map(\.self) == [changed])
        #expect(outcome.undone.isEmpty)
        #expect(try await sides.right.held().count == 3)
        #expect(try await !sides.right.has("gone"))
    }

    @Test func equalNamesInFoldersThatDifferOnlyInCaseAreTwoItems() async throws {
        let sides = try await Synced(
            [folder("A", [file("x", size: 5, seed: 2, later)]), folder("a", [file("X", size: 4, seed: 3, later)])],
            [folder("A", [file("x")]), folder("a", [file("X")])])
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.right.held() == (try await sides.left.held()))
    }

    @Test func aTemporaryFileOfSomebodyElseIsNotTouched() async throws {
        let sides = try await Synced([file("x"), file("new")], [file("gone")])
        let plan = try await sides.compared()
        let foreign = ".x" + FileName.partSuffix
        try await sides.right.put(file(foreign, size: 9, seed: 9))
        #expect(try await sides.execute(plan, leavingBehind: [foreign]).skipped == ["x": changed])
        #expect(try await sides.right.held() == [foreign: bytes(9, seed: 9), "new": bytes(1, seed: 1)])
    }

    @Test(arguments: [true, false]) func aCopyThatWasInterruptedGoesOn(_ resumes: Bool) async throws {
        let sides = try await Synced([file("x", size: 900_000, seed: 2)], [file("gone")])
        let plan = try await sides.compared()
        sides.right.hooks.on(.before, .write(".x" + FileName.partSuffix), number: 3) { throw VFSError.connectionLost }
        let outcome = try await sides.execute(plan, resumes: resumes)
        #expect(outcome.skipped.isEmpty)
        #expect(outcome.undone.isEmpty)
        #expect(try await sides.right.held() == ["x": bytes(900_000, seed: 2)])
    }

    @Test func aDestinationThatChangedDuringAnInterruptionStays() async throws {
        let sides = try await Synced([file("x", size: 900_000, seed: 2, later)], [file("x", size: 5), file("gone")])
        let plan = try await sides.compared()
        sides.right.hooks.on(.before, .write(".x" + FileName.partSuffix), number: 3) {
            try await sides.right.put(file("x", size: 5, seed: 7, time(noon + 9)))
            throw VFSError.connectionLost
        }
        #expect(try await sides.execute(plan).skipped == ["x": changed])
        #expect(try await sides.right.held() == ["x": bytes(5, seed: 7)])
    }

    @Test func aFailedCopyIsLookedAtAgainByRetry() async throws {
        let sides = try await Synced([file("x", size: 5, seed: 2, later)], [file("x", size: 5)])
        let plan = try await sides.compared()
        sides.left.hooks.on(.before, .openRead("x")) { throw VFSError.permissionDenied(.root) }
        try await sides.withEngine { engine in
            let job = try await engine.start(plan)
            #expect(try await engine.end(of: job).undone == ["x"])
            try await sides.right.put(file("x", size: 5, seed: 7, time(noon + 9)))
            try await engine.retry(job)
            #expect(try await engine.end(of: job).skipped == ["x": changed])
        }
        #expect(try await sides.right.held() == ["x": bytes(5, seed: 7)])
    }

    // MARK: Links

    /// One side has no links. They are left out towards it, and copied from the other.
    @Test func linksGoOnlyWhereThereAreLinks() async throws {
        var capabilities = Synced.server
        capabilities.symlinks = false
        let sides = try await Synced(
            [folder("l", [link("link", to: "a"), file("a")]), link("top", to: "l")],
            [folder("r", [file("b"), link("other", to: "b")])], .twoWay, rightCapabilities: capabilities)
        let outcome = try await sides.execute(sides.compared())
        #expect(outcome.skipped == ["l/link": ["symlinkSkipped"]])
        #expect(outcome.undone.isEmpty)
        #expect(try await sides.right.held().keys.sorted() == ["l", "l/a", "r", "r/b", "r/other"])
        #expect(try await sides.left.held()["r/other"] == .link(to: "b"))
        let again = try await sides.compared()
        #expect(again.actions.isEmpty)
        #expect(Set(again.entries.map(\.reason).filter { !$0.isEmpty }) == [PlanReason.linksUnsupported.rawValue])
    }
}

extension SideCall {
    fileprivate var isPermanentRemoval: Bool {
        switch self {
        case .remove, .removeMany: true
        default: false
        }
    }

    fileprivate var isRemoval: Bool { if case .trash = self { true } else { isPermanentRemoval } }
}

/// Folders that are one entry, and items whose kind has changed.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Sync_ExecutionFolders {
    private let old = folder("old", [file("a"), folder("b", [folder("c", [file("d")]), link("e", to: "d")])])
    private let oldNames: Set = ["old", "old/a", "old/b", "old/b/c", "old/b/c/d", "old/b/e"]

    /// Of a server with and without one call for many files.
    private func sides(_ bulk: Bool, exclude: [String] = []) async throws -> Synced {
        var capabilities = Synced.server
        capabilities.bulkRemove = bulk
        return try await Synced([file("new")], [old, file("gone")], exclude: exclude, rightCapabilities: capabilities)
    }

    @Test(arguments: [true, false]) func aFolderIsDeletedItemByItem(_ bulk: Bool) async throws {
        let sides = try await sides(bulk)
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(Set(try await sides.right.held().keys) == ["new"])
        #expect(sides.right.hooks.calls.values.contains(.removeMany) == bulk)
    }

    @Test func atMostAThousandFilesGoInOneCall() async throws {
        let sides = try await Synced([], [folder("old", (0..<1001).map { file("f\($0)", size: 0) })])
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.right.held().isEmpty)
        #expect(sides.right.hooks.calls.values.count { $0 == .removeMany } == 2)
    }

    @Test(arguments: [true, false]) func aNewFileDeepInAFolderStopsItsDeletion(_ bulk: Bool) async throws {
        let sides = try await sides(bulk)
        let plan = try await sides.compared()
        try await sides.right.put(file("mine", seed: 5), in: "old/b/c")
        #expect(try await sides.execute(plan).skipped == ["old": changed])
        #expect(Set(try await sides.right.held().keys) == oldNames.union(["old/b/c/mine", "new"]))
    }

    /// Also on a server where a folder is only what the names begin with.
    @Test(arguments: [true, false]) func aNewFileThatComesAfterTheCheckStays(_ bulk: Bool) async throws {
        let sides = try await sides(bulk)
        let plan = try await sides.compared()
        sides.right.hooks.on(.before, .remove("old/b/c")) {
            try await sides.right.put(file("mine", seed: 5), in: "old/b/c")
        }
        #expect(try await sides.execute(plan).skipped == ["old": changed])
        #expect(
            Set(try await sides.right.held().keys) == ["old", "old/b", "old/b/c", "old/b/c/mine", "new"])
    }

    @Test func aFileThatWasEditedInPlaceStopsTheDeletion() async throws {
        let sides = try await sides(true)
        let plan = try await sides.compared()
        try await sides.right.put(file("d", size: 1, seed: 8, later), in: "old/b/c")
        #expect(try await sides.execute(plan).skipped == ["old": changed])
        #expect(try await sides.right.held()["old/b/c/d"] == bytes(1, seed: 8))
        #expect(Set(try await sides.right.held().keys) == oldNames.union(["new"]))
    }

    /// The number of items, their bytes and the newest date stay as they were.
    enum EqualCounts: CaseIterable, Sendable { case renamed, moved, olderOfTheSameSize, swapped, linkChanged }

    private func change(_ change: EqualCounts, _ side: SyncedSide) async throws {
        switch change {
        case .renamed:
            try await side.delete("f/a")
            try await side.put(file("mine", size: 3), in: "f")
        case .moved:
            try await side.delete("f/a")
            try await side.put(file("a", size: 3), in: "f/g")
        case .olderOfTheSameSize: try await side.put(file("a", size: 3, seed: 7, time(noon - 60)), in: "f")
        case .swapped:
            try await side.put(file("a", size: 5, seed: 2), in: "f")
            try await side.put(file("b", size: 3), in: "f")
        case .linkChanged: try await side.put(link("l", to: "b"), in: "f")
        }
    }

    @Test(arguments: EqualCounts.allCases, [true, false])
    func aChangeThatKeepsTheCountsIsNoticed(_ change: EqualCounts, deletes: Bool) async throws {
        let node = folder(
            "f", [file("a", size: 3), file("b", size: 5, seed: 2), file("new", later), link("l", to: "a"), folder("g")])
        let sides = try await deletes ? Synced([file("other")], [node]) : Synced([node, file("other")], [])
        let plan = try await sides.compared()
        let before = try #require(plan.entry("f").contents)
        try await self.change(change, deletes ? sides.right : sides.left)
        let after = try await sides.compared().entry("f").contents
        #expect(after == before, "Otherwise this shows nothing")
        var expected = try await sides.right.held()
        let outcome = try await sides.execute(plan)
        #expect(outcome.skipped == ["f": changed])
        #expect(outcome.undone.isEmpty)
        expected["other"] = bytes(1, seed: 1)
        #expect(try await sides.right.held() == expected)
    }

    /// The journal keeps it for the next engine, which may be another build.
    @Test func theDigestOfAFolderDependsOnNothingButItsItems() throws {
        let entries = ["a", "b"].map { name in
            Entry(
                name: FileName(raw: Data(name.utf8)), kind: .file, size: 3, modified: time(noon), isHidden: false,
                backendSpecific: [:])
        }
        let below = path("g").components[...]
        var (first, second) = (FolderDigest(), FolderDigest())
        first.add(entries, in: [])
        first.add(entries, in: below)
        for entry in entries.reversed() {
            second.add([entry], in: below)
            second.add([entry], in: [])
        }
        #expect(first.value == second.value)
        #expect(first.value == 0x16f0_a06d_5c86_efa1)
    }

    @Test func anExcludedItemThatHasAppearedStopsTheDeletion() async throws {
        let sides = try await sides(true, exclude: ["*.keep"])
        let plan = try await sides.compared()
        try await sides.right.put(file("x.keep"), in: "old/b/c")
        #expect(try await sides.execute(plan).skipped == ["old": appeared])
        #expect(Set(try await sides.right.held().keys) == oldNames.union(["old/b/c/x.keep", "new"]))
    }

    @Test func aFolderThatCannotBeReadIsNotDeleted() async throws {
        let sides = try await sides(true)
        let plan = try await sides.compared()
        sides.right.hooks.on(.before, .list("old/b/c")) { throw VFSError.permissionDenied(.root) }
        let outcome = try await sides.execute(plan)
        #expect(outcome.undone == ["old"])
        #expect(Set(try await sides.right.held().keys) == oldNames.union(["new"]))
    }

    enum SourceChange: CaseIterable, Sendable { case added, removed, edited, excluded }

    @Test(arguments: SourceChange.allCases) func aFolderToCopyIsLookedAtAsAWhole(_ change: SourceChange) async throws {
        let sides = try await Synced([old, file("new")], [file("gone")], exclude: ["*.keep"])
        let plan = try await sides.compared()
        switch change {
        case .added: try await sides.left.put(file("mine"), in: "old/b/c")
        case .removed: try await sides.left.delete("old/b/c/d")
        case .edited: try await sides.left.put(file("d", size: 1, seed: 8, later), in: "old/b/c")
        case .excluded: try await sides.left.put(file("x.keep"), in: "old/b/c")
        }
        #expect(try await sides.execute(plan).skipped == ["old": change == .excluded ? appeared : changed])
        #expect(Set(try await sides.right.held().keys) == ["new"])
    }

    /// The exclusions count for what the lister finds later too.
    @Test func whatIsExcludedIsNotCopiedWithAFolder() async throws {
        let sides = try await Synced(
            [folder("f", [file("a"), file("x.keep"), folder("skip", [file("b")])])], [], exclude: ["*.keep", "f/skip"])
        let plan = try await sides.compared()
        #expect(try plan.entry("f").contents?.excluded == 2)
        sides.right.hooks.on(.before, .createDirectory("f")) { try await sides.left.put(file("y.keep"), in: "f") }
        #expect(try await sides.execute(plan).skipped.isEmpty)
        #expect(Set(try await sides.right.held().keys) == ["f", "f/a"])
    }

    /// The plan and the performer count alike: with a name that is listed twice, a file without a size, an excluded folder
    /// and a link.
    @Test func bothCountsOfAFolderAgree() async throws {
        let nodes = [
            file("twice", size: 3), file("sizeless", size: 4), folder("deep", [folder("skip", [file("x")])]),
            link("l", to: "x"),
        ]
        var sides = try await Synced([folder("f", nodes)], [], exclude: ["skip"])
        sides.left.listed = { entries in
            entries.flatMap { entry in
                switch entry.name.display {
                case "twice": [entry.with(size: 99, modified: later), entry]
                case "sizeless": [entry.with(modified: entry.modified)]
                default: [entry]
                }
            }
        }
        let plan = try await sides.compared()
        let entry = try plan.entry("f")
        let contents = try #require(entry.contents)
        #expect(contents.items == 4)
        #expect(contents.bytes == 3)
        #expect(contents.excluded == 1)
        #expect(contents.newest?.seconds == noon)
        let item = try ComparedItem(
            sides.left, Location(fileSystem: .local, path: path("root", "f")), of: sides.spec,
            control: RunControl(speedLimit: nil))
        let listed = try await item.check(SyncExpectation.Seen(#require(entry.left), of: entry))
        #expect(listed.count == 4)
        let outcome = try await sides.execute(plan)
        #expect(outcome.item("f")?.state == .done)
        #expect(outcome.undone.isEmpty)
        #expect(
            Set(try await sides.right.held().keys) == ["f", "f/twice", "f/sizeless", "f/deep", "f/l"])
    }

    @Test(arguments: [SyncSpec.Mode.oneWay, .twoWay])
    func anOverrideNeverDeletesAFolderWithExcludedItems(_ mode: SyncSpec.Mode) async throws {
        let sides = try await Synced(
            [file("new")], [folder("f", [file("a"), file("x.keep")]), file("extra")], mode, exclude: ["*.keep"])
        let plan = try await sides.compared()
        let outcome = try await sides.execute(
            plan, overrides: [plan.override("f", .deleteRight), plan.override("extra", .deleteRight)])
        #expect(outcome.skipped == ["f": refused])
        #expect(Set(try await sides.right.held().keys) == ["f", "f/a", "f/x.keep", "new"])
    }

    // MARK: Another kind

    private static let kinds = [
        file("x", size: 5, seed: 2), folder("x", [file("a"), folder("b", [file("c")])]), link("x", to: "new"),
    ]
    private static let pairs = kinds.indices.flatMap { first in
        kinds.indices.filter { $0 != first }.map { [first, $0] }
    }

    private func pair(_ pair: [Int], _ direction: SyncSpec.Direction = .leftToRight) async throws -> Synced {
        try await Synced([Self.kinds[pair[0]], file("new")], [Self.kinds[pair[1]], file("gone")])
    }

    @Test(arguments: pairs) func anItemOfAnotherKindIsReplaced(_ indices: [Int]) async throws {
        let sides = try await pair(indices)
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.right.held() == (try await sides.left.held()))
    }

    @Test func aLinkWithAnotherTargetIsReplaced() async throws {
        let sides = try await Synced([link("x", to: "a")], [link("x", to: "b")])
        #expect(try await sides.execute(sides.compared()).skipped.isEmpty)
        #expect(try await sides.right.held() == ["x": .link(to: "a")])
    }

    @Test(arguments: pairs) func theOtherKindStaysIfTheSourceHasGone(_ indices: [Int]) async throws {
        let sides = try await pair(indices)
        let plan = try await sides.compared()
        try await sides.left.delete("x")
        try await staysAsItWas(sides, plan, skipped: true)
    }

    @Test(arguments: pairs) func theOtherKindStaysIfTheSourceHasChanged(_ indices: [Int]) async throws {
        let sides = try await pair(indices)
        let plan = try await sides.compared()
        switch indices[0] {
        case 0: try await sides.left.put(file("x", size: 5, seed: 3, later))
        case 1: try await sides.left.put(file("more"), in: "x/b")
        default: try await sides.left.put(link("x", to: "elsewhere"))
        }
        try await staysAsItWas(sides, plan, skipped: true)
    }

    @Test(arguments: pairs.filter { $0[0] != 2 }) func theOtherKindStaysIfTheSourceCannotBeRead(
        _ indices: [Int]
    ) async throws {
        let sides = try await pair(indices)
        let plan = try await sides.compared()
        if indices[0] == 0 {
            sides.left.hooks.on(.before, .openRead("x")) { throw VFSError.permissionDenied(.root) }
        } else {
            sides.left.hooks.on(.before, .list("x/b")) { throw VFSError.permissionDenied(.root) }
        }
        try await staysAsItWas(sides, plan, skipped: false)
    }

    @Test(arguments: pairs) func theOtherKindStaysIfItHasChanged(_ indices: [Int]) async throws {
        let sides = try await pair(indices)
        let plan = try await sides.compared()
        switch indices[1] {
        case 0: try await sides.right.put(file("x", size: 5, seed: 3, later))
        case 1: try await sides.right.put(file("more"), in: "x/b")
        default: try await sides.right.put(link("x", to: "elsewhere"))
        }
        try await staysAsItWas(sides, plan, skipped: true)
    }

    private func staysAsItWas(_ sides: Synced, _ plan: TreeComparison.Result, skipped: Bool) async throws {
        var expected = try await sides.right.held()
        let outcome = try await sides.execute(plan)
        #expect(outcome.skipped == (skipped ? ["x": changed] : [:]))
        #expect(outcome.undone == (skipped ? [] : ["x"]))
        expected["new"] = bytes(1, seed: 1)
        expected["gone"] = nil
        #expect(try await sides.right.held() == expected)
    }

    @Test func aFileStaysIfTheServerHasNoLinksToReplaceItWith() async throws {
        var capabilities = Synced.server
        capabilities.symlinks = false
        let sides = try await Synced(
            [link("x", to: "a")], [file("x")], .twoWay, rightCapabilities: capabilities)
        let plan = try await sides.compared()
        let outcome = try await sides.execute(plan, overrides: [plan.override("x", .copyToRight)])
        #expect(outcome.skipped == ["x": refused])
        #expect(try await sides.right.held() == ["x": bytes(1, seed: 1)])
    }
}

/// A pause, a lost connection and a lost engine at every step that matters.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Sync_ExecutionRecovery {
    private func sides(_ left: [TreeNode], _ right: [TreeNode]) async throws -> Synced {
        var capabilities = Synced.server
        capabilities.bulkRemove = false
        return try await Synced(left, right, rightCapabilities: capabilities)
    }

    private let old = folder("old", [file("a"), file("b"), folder("c", [file("d")])])

    enum Meanwhile: CaseIterable, Sendable { case nothing, newFile, editedFile, sourceBack }

    private func happen(_ change: Meanwhile, _ sides: Synced) async throws {
        switch change {
        case .nothing: break
        case .newFile: try await sides.right.put(file("mine"), in: "old/c")
        case .editedFile: try await sides.right.put(file("d", size: 1, seed: 6, later), in: "old/c")
        case .sourceBack: try await sides.left.put(folder("old"))
        }
    }

    private func check(_ outcome: SyncOutcome, _ change: Meanwhile, _ sides: Synced) async throws {
        #expect(outcome.undone.isEmpty)
        #expect(outcome.skipped == (change == .nothing ? [:] : ["old": changed]))
        let left = try await sides.right.held()
        // The one that was removed before, and what is still there in any other case.
        #expect(left["old/a"] == nil || left["old/b"] == nil)
        #expect((left["old/c/d"] != nil) == (change != .nothing))
        #expect((left["old/c/mine"] != nil) == (change == .newFile))
        if change == .nothing { #expect(left.isEmpty) }
    }

    @Test(arguments: Meanwhile.allCases) func aDeletionThatWasPausedIsCheckedAgain(_ change: Meanwhile) async throws {
        let sides = try await sides([], [old])
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            let reached = Recorder<Void>()
            sides.right.hooks.on(.before, .remove("old/b")) {
                reached.append(())
                // Until the pause has reached the run.
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
                throw CancellationError()
            }
            let job = try await engine.start(plan)
            while reached.values.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            try await engine.pause(job)
            while try await engine.items(of: job).first?.state != .paused {
                try await Task.sleep(for: .milliseconds(2))
            }
            #expect(try await !sides.right.has("old/a"))
            #expect(try await sides.right.has("old/b"))
            try await happen(change, sides)
            try await engine.resume(job)
            try await check(engine.end(of: job), change, sides)
        }
    }

    @Test(arguments: Meanwhile.allCases)
    func aDeletionThatLostItsConnectionIsCheckedAgain(_ change: Meanwhile) async throws {
        let sides = try await sides([], [old])
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            sides.right.hooks.on(.after, .remove("old/a")) {
                try await engine.setConnected(false)
                throw VFSError.connectionLost
            }
            let job = try await engine.start(plan)
            try await engine.job(job) { $0 == .waitingForConnection }
            try await happen(change, sides)
            try await engine.setConnected(true)
            try await check(engine.end(of: job), change, sides)
        }
    }

    @Test(arguments: Meanwhile.allCases) func aDeletionGoesOnAfterACrash(_ change: Meanwhile) async throws {
        let sides = try await sides([], [old])
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            await engine.lose(.after, .remove("old/a"), on: sides.right)
            let job = try await engine.start(plan)
            try await engine.reopen { try await happen(change, sides) }
            try await check(engine.end(of: job), change, sides)
        }
    }

    /// Nothing but the answer was lost.
    @Test(arguments: [file("old"), folder("old", [file("a")])])
    func aDeletionThatWasDoneBeforeTheCrashIsDone(_ node: TreeNode) async throws {
        let sides = try await sides([], [node])
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            await engine.lose(.after, .remove("old"), on: sides.right)
            let job = try await engine.start(plan)
            try await engine.reopen()
            let outcome = try await engine.end(of: job)
            #expect(outcome.skipped.isEmpty)
            #expect(outcome.undone.isEmpty)
        }
        #expect(try await sides.right.held().isEmpty)
    }

    @Test func aTrashThatWasDoneBeforeTheCrashIsDone() async throws {
        let sides = try await Synced([folder("old", [file("a")])], [], .mirror, .rightToLeft)
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            await engine.lose(.after, .trash("old"), on: sides.left)
            let job = try await engine.start(plan)
            try await engine.reopen()
            #expect(try await engine.end(of: job).skipped.isEmpty)
        }
        #expect(try await sides.left.held().isEmpty)
        #expect(try await sides.left.trashed() == ["old", "old/a"])
    }

    /// Where a copy of `x` over an older one can be when the engine is lost.
    private static let part = ".x" + FileName.partSuffix
    private static let aside = ".x" + FileName.oldSuffix
    private static let steps: [(Moment, SideCall, number: Int)] = [
        (.before, .stat("x"), 2), (.after, .openWrite(part), 1), (.after, .write(part), 2),
        (.before, .rename(to: "x"), 1), (.after, .rename(to: "x"), 1),
        (.before, .rename(to: aside), 1), (.after, .rename(to: aside), 1), (.before, .remove(aside), 1),
    ]

    @Test(arguments: steps.indices, [true, false])
    func aCopyGoesOnAfterACrash(_ step: Int, isChanged: Bool) async throws {
        let (moment, call, number) = Self.steps[step]
        // The last three are of a server that cannot replace a file at once.
        for isAtomic in step < 3 ? [true, false] : [step < 5] {
            var capabilities = Synced.server
            capabilities.atomicRename = isAtomic
            let sides = try await Synced(
                [file("x", size: 600_000, seed: 2, later)], [file("x", size: 5), file("gone")],
                rightCapabilities: capabilities)
            let plan = try await sides.compared()
            try await sides.withEngine { engine in
                await engine.lose(moment, call, on: sides.right, number: number)
                let job = try await engine.start(plan)
                try await engine.reopen {
                    if isChanged { try await sides.right.put(file("x", size: 6, seed: 7, time(noon + 9))) }
                }
                let isAside = step == 6 || step == 7
                if isChanged, isAside {
                    // The old file is still there under its other name, which nobody may give up.
                    _ = try await engine.end(of: job, leavingBehind: [Self.part, Self.aside])
                    #expect(try await sides.right.held()["x"] == bytes(6, seed: 7))
                    if step == 6 { #expect(try await sides.right.held()[Self.aside] == bytes(5, seed: 1)) }
                    return
                }
                let outcome = try await engine.end(of: job)
                #expect(outcome.undone.isEmpty)
                #expect(outcome.skipped == (isChanged ? ["x": changed] : [:]))
                #expect(try await sides.right.held() == ["x": isChanged ? bytes(6, seed: 7) : bytes(600_000, seed: 2)])
            }
        }
    }

    /// The first engine has removed what was of another kind, and not copied yet.
    @Test(
        arguments: [
            folder("x", [file("a"), folder("b", [file("c")])]), file("x"), link("x", to: "there"),
        ], [file("x", size: 5, seed: 2), folder("x", [file("new")])])
    func anItemOfAnotherKindIsCopiedAfterACrash(_ other: TreeNode, _ source: TreeNode) async throws {
        if source.content.isFile == other.content.isFile, source.content.isFile || other.content.isFolder { return }
        for number in 0..<2 {
            let sides = try await sides([source], [other])
            let plan = try await sides.compared()
            try await sides.withEngine { engine in
                if number == 0 {
                    await engine.lose(.after, .remove("x"), on: sides.right)
                } else {
                    // The journal knows by now that nothing is there.
                    let first: SideCall = source.content.isFile ? .openWrite(Self.part) : .createDirectory("x")
                    await engine.lose(.before, first, on: sides.right)
                }
                let job = try await engine.start(plan)
                try await engine.reopen()
                let outcome = try await engine.end(of: job)
                #expect(outcome.skipped.isEmpty)
                #expect(outcome.undone.isEmpty)
            }
            #expect(try await sides.right.held() == (try await sides.left.held()))
        }
    }

    @Test func aFolderThatIsBeingCopiedGoesOnAfterACrash() async throws {
        let sides = try await sides([old, folder("more", [file("x")])], [file("gone")])
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            await engine.lose(.after, .createDirectory("old/c"), on: sides.right)
            let job = try await engine.start(plan)
            try await engine.reopen()
            #expect(try await engine.end(of: job).skipped.isEmpty)
        }
        #expect(try await sides.right.held() == (try await sides.left.held()))
    }

    /// A store that gives an object its name when the upload ends.
    @Test(arguments: [false, true]) func anUploadWhoseAnswerWasLostIsRecognised(_ isSomebodyElses: Bool) async throws {
        var capabilities = Synced.server
        capabilities.sinkPublishesAtomically = true
        capabilities.atomicRename = false
        capabilities.symlinks = false
        let sides = try await Synced(
            [file("x", size: 200_000, seed: 2, later)], [file("x", size: 5), file("gone")],
            rightCapabilities: capabilities)
        let plan = try await sides.compared()
        try await sides.withEngine { engine in
            await engine.lose(.after, .write("x"), on: sides.right)
            let job = try await engine.start(plan)
            try await engine.reopen {
                if isSomebodyElses { try await sides.right.put(file("x", size: 6, seed: 7, time(noon + 9))) }
            }
            let outcome = try await engine.end(of: job)
            #expect(outcome.skipped == (isSomebodyElses ? ["x": changed] : [:]))
        }
        #expect(try await sides.right.held() == ["x": isSomebodyElses ? bytes(6, seed: 7) : bytes(200_000, seed: 2)])
    }
}

extension TreeNode.Content {
    fileprivate var isFile: Bool { if case .file = self { true } else { false } }
    fileprivate var isFolder: Bool { if case .directory = self { true } else { false } }
}
