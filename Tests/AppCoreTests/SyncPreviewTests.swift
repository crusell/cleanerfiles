import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// An entry of a plan. `path` is below both roots, with a slash between the names.
func syncEntry(
    _ index: Int, _ path: String, _ difference: SyncPlanEntry.Difference, left: Entry.Kind? = nil,
    right: Entry.Kind? = nil, _ action: SyncPlanEntry.Action = .skip, _ reason: PlanReason? = nil,
    contents: SyncPlanEntry.Contents? = nil, size: UInt64 = 10, error: VFSError? = nil, isConflict: Bool = false
) -> SyncPlanEntry {
    let names = path.split(separator: "/").map { name(String($0)) }
    func item(_ kind: Entry.Kind?) -> Entry? {
        kind.map {
            Entry(
                name: names.last!, kind: $0, size: $0 == .file ? size : nil, isHidden: false, backendSpecific: [:])
        }
    }
    return SyncPlanEntry(
        index: index, relativePath: names, kind: left ?? right ?? .file, left: item(left), right: item(right),
        contents: contents, difference: difference, action: action, reason: reason?.rawValue ?? "", error: error,
        isConflict: isConflict)
}

func syncSpec(_ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction = .leftToRight) throws -> SyncSpec {
    SyncSpec(left: try location("left"), right: try location("right"), mode: mode, direction: direction)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SyncPreview {
    private static let actions: [SyncPlanEntry.Action] = [
        .copyToRight, .copyToLeft, .deleteLeft, .deleteRight, .skip,
    ]

    /// One-way, left to right.
    ///
    ///     docs          both
    ///       new         copied
    ///       old         updated
    ///       same        identical
    ///       deep        both
    ///         clash     conflict
    ///     extra         only on the right, no reason
    ///     later         the destination is newer
    ///     locked        unreadable
    ///     same          identical
    private static let entries = [
        syncEntry(0, "same", .identical, left: .file, right: .file),
        syncEntry(1, "docs", .identical, left: .directory, right: .directory),
        syncEntry(2, "later", .rightNewer, left: .file, right: .file, .skip, .destinationNewer),
        syncEntry(3, "extra", .rightOnly, right: .file),
        syncEntry(4, "locked", .unreadable, left: .directory, right: .directory, error: .readOnly, isConflict: true),
        syncEntry(5, "docs/old", .leftNewer, left: .file, right: .file, .copyToRight),
        syncEntry(6, "docs/new", .leftOnly, left: .file, .copyToRight),
        syncEntry(7, "docs/same", .identical, left: .file, right: .file),
        syncEntry(8, "docs/deep", .identical, left: .directory, right: .directory),
        syncEntry(
            9, "docs/deep/clash", .differentUndetermined, left: .file, right: .file, .skip, .orderUnclear,
            isConflict: true),
    ]

    private func preview(_ entries: [SyncPlanEntry] = entries, _ mode: SyncSpec.Mode = .oneWay) throws -> SyncPreview {
        SyncPreview(spec: try syncSpec(mode), entries: entries)
    }

    /// The names of the rows, with two spaces for each level.
    private func shown(_ preview: SyncPreview) -> [String] {
        preview.rows.map { row in
            String(repeating: "  ", count: row.depth) + preview.entry(row.id).relativePath.last!.display
        }
    }

    /// The counts of what the entries would do now, counted afresh.
    private func recounted(_ preview: SyncPreview, _ entries: [SyncPlanEntry]) -> SyncPlan.Counts {
        .counting(entries.map { preview.entry($0.index) })
    }

    // MARK: Rows

    @Test func changesShowWhatThePlanActsOnAndWhatNeedsALookWithItsFolders() throws {
        let preview = try preview()
        #expect(preview.isComplete && preview.filter == .changes)
        #expect(shown(preview) == ["docs", "  deep", "    clash", "  new", "  old", "later", "locked"])
        let docs = try #require(preview.rows.first)
        #expect(docs == SyncPreview.Row(id: 1, depth: 0, isExpandable: true, isExpanded: true))
        #expect(preview.rows.last?.isExpandable == false)
    }

    @Test func theOtherFiltersShowEverythingOrOnlyConflicts() throws {
        let preview = try preview()
        preview.filter = .all
        #expect(
            shown(preview) == [
                "docs", "  deep", "    clash", "  new", "  old", "  same", "extra", "later", "locked", "same",
            ])
        preview.filter = .conflicts
        #expect(shown(preview) == ["docs", "  deep", "    clash", "locked"])
    }

    @Test func theLabelsOfTheFiltersCountEntriesAndNotTheFoldersAboveThem() throws {
        let preview = try preview()
        #expect(SyncPreview.Filter.allCases.map(preview.count) == [10, 5, 2])
        preview.setAction(.copyToRight, for: [9])
        preview.nameFilter = "new"
        #expect(SyncPreview.Filter.allCases.map(preview.count) == [10, 5, 2])
    }

    @Test func siblingsAreInNaturalOrderAndNotInThatOfThePlan() throws {
        let preview = try preview(
            ["b", "item 10", "A", "item 9"].enumerated().map {
                syncEntry($0.offset, $0.element, .leftOnly, left: .file, .copyToRight)
            })
        #expect(shown(preview) == ["A", "b", "item 9", "item 10"])
    }

    @Test func aCollapsedFolderHidesWhatIsInIt() throws {
        let preview = try preview()
        preview.setExpanded(false, 1)
        #expect(shown(preview) == ["docs", "later", "locked"])
        #expect(preview.rows.first?.isExpandable == true && preview.rows.first?.isExpanded == false)
        preview.setExpanded(true, 1)
        #expect(shown(preview).count == 7)
    }

    @Test func theNameFilterFindsNamesInCollapsedFoldersTooWhateverTheirCase() throws {
        let preview = try preview()
        preview.setExpanded(false, 1)
        preview.nameFilter = "CLA"
        #expect(shown(preview) == ["docs", "  deep", "    clash"])
        preview.nameFilter = "same"
        #expect(shown(preview).isEmpty, "Identical items are no changes")
        preview.nameFilter = ""
        #expect(shown(preview).count == 7)
    }

    @Test func aChangeOfAnActionMovesNoRow() throws {
        let preview = try preview()
        let rows = preview.rows
        preview.setIncluded(false, for: [1, 2, 5, 6])
        preview.setAction(.deleteRight, for: [9])
        #expect(preview.rows == rows)
        preview.setExpanded(false, 1)
        preview.setExpanded(true, 1)
        #expect(preview.rows == rows)
    }

    @Test func reviewDeletionsShowsWhatIsDeletedNowAndKeepsItWhileItIsShown() throws {
        let preview = try preview()
        preview.setAction(.deleteRight, for: [7, 3])
        preview.setExpanded(false, 1)
        preview.onlyDeletions = true
        #expect(shown(preview) == ["docs", "  same", "extra"], "Whatever the filter says")
        preview.setIncluded(false, for: [3])
        preview.setExpanded(false, 1)
        #expect(shown(preview) == ["docs", "extra"])
        preview.onlyDeletions = false
        #expect(shown(preview).count == 7)
    }

    @Test func reviewingDeletionsAgainShowsThoseThatHaveComeSince() throws {
        let preview = try preview()
        preview.setAction(.deleteRight, for: [3])
        preview.onlyDeletions = true
        preview.setAction(.deleteRight, for: [7])
        preview.nameFilter = "extra"
        #expect(shown(preview) == ["extra"])
        preview.reviewDeletions()
        #expect(shown(preview) == ["docs", "  same", "extra"] && preview.nameFilter.isEmpty)
    }

    @Test func aReplacementOfAnotherKindIsADeletionToReview() throws {
        let preview = try preview(
            [syncEntry(0, "a", .typeMismatch, left: .file, right: .file, .copyToRight)], .mirror)
        preview.onlyDeletions = true
        #expect(shown(preview) == ["a"])
    }

    // MARK: Actions

    @Test func anActionChangesOnlyTheCopyOfTheModelAndIsSentAsAnOverride() throws {
        let preview = try preview()
        preview.setAction(.copyToLeft, for: [5])
        preview.setAction(.copyToLeft, for: [2])
        #expect(preview.entry(5).action == .copyToLeft && preview.isOverridden(5))
        #expect(!preview.isOverridden(6))
        #expect(
            preview.overrides == [
                SyncOverride(entryIndex: 2, action: .copyToLeft), SyncOverride(entryIndex: 5, action: .copyToLeft),
            ])
        preview.setAction(.copyToRight, for: [5])
        #expect(!preview.isOverridden(5), "It is what the plan says")
        #expect(preview.overrides.map(\.entryIndex) == [2])
    }

    @Test func aRowThatIsUncheckedIsSkippedAndCheckedAgainDoesWhatThePlanSays() throws {
        let preview = try preview()
        let counts = preview.counts
        preview.setIncluded(false, for: [5])
        #expect(preview.overrides == [SyncOverride(entryIndex: 5, action: .skip)])
        #expect(preview.counts.update == 0)
        preview.setIncluded(true, for: [5, 9])
        #expect(preview.overrides.isEmpty && preview.counts == counts)
        #expect(preview.entry(9).action == .skip, "A conflict needs an action and not only the check mark")
    }

    @Test func anActionThatIsNotAllowedChangesNothing() throws {
        let preview = try preview()
        preview.setAction(.copyToRight, for: [3])  // not on the left
        preview.setAction(.deleteLeft, for: [4])  // unreadable
        #expect(preview.overrides.isEmpty)
    }

    @Test func theActionOfAFolderAppliesToWhatIsInItExceptRowsThatTheUserHasChanged() throws {
        let preview = try preview()
        preview.setAction(.skip, for: [6])
        preview.setAction(.copyToLeft, for: [1])
        // The new item is not on the right, and the folders themselves and the identical file have nothing to copy.
        #expect(preview.overrides.map(\.entryIndex) == [5, 6, 9])
        #expect([5, 9].allSatisfy { preview.entry($0).action == .copyToLeft })
        #expect(preview.entry(6).action == .skip)

        // What the folder has changed is not the user's own choice, so the folder changes it again.
        preview.setAction(.deleteRight, for: [1])
        #expect([5, 7, 9].allSatisfy { preview.entry($0).action == .deleteRight })
        // And a copy no longer deletes the identical file.
        preview.setAction(.copyToLeft, for: [1])
        #expect(preview.entry(7).action == .skip && preview.counts.delete == 0 && preview.counts.update == 2)
        preview.setIncluded(true, for: [1])
        #expect(preview.overrides == [SyncOverride(entryIndex: 6, action: .skip)])
        #expect(preview.counts == recounted(preview, Self.entries))
    }

    @Test func aFolderAndARowInItThatAreSelectedTogetherGetTheSameAction() throws {
        let preview = try preview()
        preview.setAction(.skip, for: [5])
        preview.setAction(.copyToLeft, for: [1, 5])
        #expect(preview.entry(5).action == .copyToLeft)
    }

    /// Mirror keeps it for an excluded item and deletes the rest, so it is no pair and yet has rows in it.
    @Test func aKeptFolderThatIsCopiedBackTakesAlongWhatIsInIt() throws {
        let preview = try preview(
            [
                syncEntry(0, "kept", .rightOnly, right: .directory, .skip, .containsExcluded),
                syncEntry(1, "kept/a", .rightOnly, right: .file, .deleteRight),
                syncEntry(2, "kept/b", .rightOnly, right: .file, .deleteRight),
            ], .mirror)
        #expect(preview.counts.delete == 2)
        #expect(preview.allowedActions(0) == [.copyToLeft, .deleteRight, .skip])
        preview.setAction(.copyToLeft, for: [0])
        #expect([0, 1, 2].map { preview.entry($0).action } == [.copyToLeft, .skip, .skip])
        #expect(preview.counts.delete == 0)
        preview.setAction(.deleteRight, for: [0])
        #expect([0, 1, 2].map { preview.entry($0).action } == [.skip, .deleteRight, .deleteRight])
        preview.setIncluded(false, for: [0])
        #expect(preview.counts == SyncPlan.Counts())
        preview.setIncluded(true, for: [0])
        #expect(preview.overrides.isEmpty && preview.counts.delete == 2)
    }

    @Test func whatIsCopiedWithItsFolderHasNoActionOfItsOwn() throws {
        let preview = try preview(
            [
                syncEntry(0, "kept", .rightOnly, right: .directory, .skip, .containsExcluded),
                syncEntry(1, "kept/a", .rightOnly, right: .file, .deleteRight),
                syncEntry(2, "kept/b", .rightOnly, right: .file, .deleteRight),
            ], .mirror)
        preview.setAction(.copyToLeft, for: [1])
        #expect(preview.overrides.isEmpty, "The left side has no folder for it")
        preview.setIncluded(false, for: [1])
        preview.setAction(.copyToLeft, for: [0])
        #expect(preview.counts.copy == 1)
        #expect(
            preview.overrides == [0, 1, 2].map { SyncOverride(entryIndex: $0, action: $0 == 0 ? .copyToLeft : .skip) })
        for id in [1, 2] {
            #expect(preview.isCopiedWithFolder(id) && preview.allowedActions(id).isEmpty)
            preview.setAction(.deleteRight, for: [id])
            preview.setIncluded(true, for: [id])
            #expect(preview.entry(id).action == .skip)
        }
        preview.setIncluded(true, for: [0])
        #expect(!preview.isCopiedWithFolder(2) && preview.allowedActions(2) == [.deleteRight, .skip])
        #expect(preview.entry(2).action == .deleteRight)
    }

    private static let differences: [SyncPlanEntry.Difference] = [
        .identical, .leftOnly, .rightOnly, .leftNewer, .rightNewer, .differentUndetermined, .typeMismatch,
        .caseCollision, .unreadable,
    ]

    /// Every difference with every reason and every kind on either side, also where the engine never says so.
    private static let possible: [SyncPlanEntry] = {
        let kinds: [Entry.Kind?] = [nil, .file, .directory, .symlink, .other]
        let contents: [SyncPlanEntry.Contents?] = [nil, .init(items: 2), .init(items: 2, excluded: 1)]
        var entries: [SyncPlanEntry] = []
        for difference in differences {
            for reason in [nil] + PlanReason.allCases.map(Optional.some) {
                for left in kinds {
                    for right in kinds where left != nil || right != nil {
                        for contents in contents {
                            entries.append(
                                syncEntry(
                                    entries.count, "folder/\(entries.count)", difference, left: left, right: right,
                                    .skip, reason, contents: contents))
                        }
                    }
                }
            }
        }
        return entries
    }()

    @Test func noActionThatIsOfferedIsRefusedByTheEngine() throws {
        let entries = Self.possible
        let preview = try preview(entries)
        for entry in entries {
            let offered = preview.allowedActions(entry.index)
            #expect(offered == Self.actions.filter { entry.allows($0) })
            for action in offered {
                preview.setAction(action, for: [entry.index])
                #expect(preview.entry(entry.index).action == action)
            }
        }
    }

    @Test(arguments: [SyncPlanEntry.Action.copyToRight, .copyToLeft, .deleteLeft, .deleteRight])
    func nothingThatAFolderPassesOnIsRefusedByTheEngine(action: SyncPlanEntry.Action) throws {
        let folder = syncEntry(0, "folder", .identical, left: .directory, right: .directory)
        let entries =
            [folder]
            + Self.possible.map {
                var entry = $0
                entry.index += 1
                return entry
            }
        let preview = try preview(entries)
        #expect(preview.allowedActions(0) == Self.actions)
        preview.setAction(action, for: [0])
        let overrides = preview.overrides
        #expect(overrides.allSatisfy { entries[$0.entryIndex].allows($0.action) && $0.action == action })
        let isCopy = action == .copyToRight || action == .copyToLeft
        #expect(overrides.count == entries.count { $0.allows(action) && !(isCopy && $0.difference == .identical) })
        #expect(preview.counts == recounted(preview, entries))
    }

    @Test func aFolderOffersOnlyWhatSomethingInItAllows() throws {
        let preview = try preview([
            syncEntry(0, "a", .identical, left: .directory, right: .directory),
            syncEntry(1, "a/b", .leftOnly, left: .file, .copyToRight),
            syncEntry(2, "empty", .identical, left: .directory, right: .directory),
            syncEntry(3, "same", .identical, left: .directory, right: .directory),
            syncEntry(4, "same/c", .identical, left: .file, right: .file),
        ])
        #expect(preview.allowedActions(0) == [.copyToRight, .deleteLeft, .skip])
        #expect(preview.allowedActions(2) == [.skip])
        #expect(preview.allowedActions(3) == [.deleteLeft, .deleteRight, .skip], "There is nothing to copy")
    }

    // MARK: Numbers

    /// A folder with three files and a folder in it: five items.
    private static let folder = SyncPlanEntry.Contents(items: 4, bytes: 300)

    @Test(arguments: [SyncSpec.Direction.leftToRight, .rightToLeft])
    func aFolderThatMirrorDeletesCountsWithEverythingInIt(direction: SyncSpec.Direction) throws {
        let toRight = direction == .leftToRight
        let (loser, other): (SyncSide, SyncSide) = toRight ? (.right, .left) : (.left, .right)
        let old = syncEntry(
            0, "old", toRight ? .rightOnly : .leftOnly, left: toRight ? nil : .directory,
            right: toRight ? .directory : nil, toRight ? .deleteRight : .deleteLeft, contents: Self.folder)
        let new = syncEntry(
            1, "new", toRight ? .leftOnly : .rightOnly, left: toRight ? .file : nil, right: toRight ? nil : .file,
            toRight ? .copyToRight : .copyToLeft)
        let preview = SyncPreview(spec: try syncSpec(.mirror, direction), entries: [old, new])
        func check(_ deleted: Int) {
            #expect(preview.deletions == [loser: deleted, other: 0])
            #expect(preview.counts == SyncPlan.Counts(copy: 1, delete: deleted, bytesToCopy: 10))
            #expect(preview.actionCount == deleted + 1)
        }
        check(5)
        preview.setIncluded(false, for: [0])
        check(0)
        preview.setIncluded(true, for: [0])
        check(5)
        #expect(preview.count(.all) == 2, "Only the labels count entries")
    }

    @Test func aReplacementOfAnotherKindCountsWhatItRemovesOnTheSideThatItIsCopiedTo() throws {
        let preview = try preview(
            [syncEntry(0, "a", .typeMismatch, left: .file, right: .directory, .copyToRight, contents: Self.folder)],
            .mirror)
        #expect(preview.counts == SyncPlan.Counts(copy: 1, delete: 5, bytesToCopy: 10))
        #expect(preview.deletions == [.left: 0, .right: 5] && preview.actionCount == 6)
        preview.setIncluded(false, for: [0])
        #expect(preview.counts == SyncPlan.Counts() && preview.deletions == [.left: 0, .right: 0])
        preview.setIncluded(true, for: [0])
        #expect(preview.deletions == [.left: 0, .right: 5] && preview.actionCount == 6)
        preview.setAction(.copyToLeft, for: [0])
        #expect(preview.counts == SyncPlan.Counts(copy: 5, delete: 1, bytesToCopy: 300))
        #expect(preview.deletions == [.left: 1, .right: 0] && preview.actionCount == 6)
    }

    @Test func aConflictWithAnActionIsNoConflictAnyMoreAndKeepsItsReason() throws {
        let preview = try preview()
        #expect(preview.counts.conflict == 1 && preview.counts.error == 1)
        preview.setAction(.copyToRight, for: [9])
        let entry = preview.entry(9)
        #expect(!entry.isConflict && entry.reason == PlanReason.orderUnclear.rawValue)
        #expect(preview.counts.conflict == 0 && preview.counts.update == 2)
        preview.setIncluded(false, for: [9])
        #expect(preview.entry(9).isConflict && preview.counts.conflict == 1)
    }

    @Test func numbersThatHaveReachedTheirMaximumAreCountedAgain() throws {
        let huge = SyncPlanEntry.Contents(items: .max, bytes: .max)
        let preview = try preview(
            [
                syncEntry(0, "a", .leftOnly, left: .directory, .copyToRight, contents: huge),
                syncEntry(1, "b", .leftOnly, left: .file, .copyToRight),
                syncEntry(2, "c", .rightOnly, right: .directory, .deleteRight, contents: huge),
                syncEntry(3, "d", .rightOnly, right: .file, .deleteRight),
            ], .mirror)
        #expect(preview.counts.copy == .max && preview.counts.bytesToCopy == .max)
        #expect(preview.deletions[.right] == .max && preview.actionCount == .max)
        preview.setIncluded(false, for: [0, 2])
        #expect(preview.counts == SyncPlan.Counts(copy: 1, delete: 1, bytesToCopy: 10))
        #expect(preview.deletions == [.left: 0, .right: 1] && preview.actionCount == 2)
    }

    @Test func mirrorFromAnEmptyFolderIsSaid() throws {
        let extra = syncEntry(0, "a", .rightOnly, right: .file, .deleteRight)
        #expect(try preview([extra], .mirror).isSourceEmpty)
        #expect(try !preview([extra], .oneWay).isSourceEmpty)
        #expect(SyncPreview(spec: try syncSpec(.mirror, .rightToLeft), entries: [extra]).isSourceEmpty == false)
        let both = syncEntry(1, "b", .identical, left: .file, right: .file)
        #expect(try !preview([extra, both], .mirror).isSourceEmpty)
    }

    // MARK: Size

    /// The model alone; the table has a measurement of its own.
    @Test func aLargePlanChangesWithoutALongStep() throws {
        var entries = [syncEntry(0, "folder", .identical, left: .directory, right: .directory)]
        for index in 1...10_000 {
            entries.append(syncEntry(index, "folder/\(index)", .leftNewer, left: .file, right: .file, .copyToRight))
        }
        let preview = try preview(entries)
        let steps: [(String, () -> Void)] = [
            ("one action", { preview.setAction(.skip, for: [7]) }),
            ("the action of the folder", { preview.setAction(.copyToLeft, for: [0]) }),
            ("collapse", { preview.setExpanded(false, 0) }), ("expand", { preview.setExpanded(true, 0) }),
            ("filter", { preview.filter = .all }), ("name", { preview.nameFilter = "99" }),
            ("deletions", { preview.onlyDeletions = true }),
        ]
        for (name, step) in steps {
            let time = ContinuousClock().measure(step)
            print("SyncPreview, 10,000 entries, \(name): \(time)")
            #expect(time < .seconds(2), "\(name)")
        }
    }
}
