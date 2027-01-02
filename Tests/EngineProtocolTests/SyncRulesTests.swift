import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

private func entry(
    _ difference: SyncPlanEntry.Difference, left: Entry.Kind? = nil, right: Entry.Kind? = nil,
    action: SyncPlanEntry.Action = .skip, reason: PlanReason? = nil, contents: SyncPlanEntry.Contents? = nil,
    error: VFSError? = nil, isConflict: Bool = false
) -> SyncPlanEntry {
    func item(_ kind: Entry.Kind?) -> Entry? {
        kind.map {
            Entry(name: FileName(raw: Data("a".utf8)), kind: $0, size: 10, isHidden: false, backendSpecific: [:])
        }
    }
    return SyncPlanEntry(
        index: 0, relativePath: [FileName(raw: Data("a".utf8))], kind: left ?? right ?? .file, left: item(left),
        right: item(right), contents: contents, difference: difference, action: action,
        reason: reason?.rawValue ?? "", error: error, isConflict: isConflict)
}

private let actions: [SyncPlanEntry.Action] = [.copyToRight, .copyToLeft, .deleteLeft, .deleteRight, .skip]

@Suite(.tags(.unit))
struct Unit_Sync_Rules {
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let entry: SyncPlanEntry
        /// Without `skip`, which is always one of them.
        let allowed: [SyncPlanEntry.Action]

        init(_ name: String, _ entry: SyncPlanEntry, _ allowed: [SyncPlanEntry.Action]) {
            testDescription = name
            self.entry = entry
            self.allowed = allowed
        }
    }

    static let everything: [SyncPlanEntry.Action] = [.copyToRight, .copyToLeft, .deleteLeft, .deleteRight]
    static let excluded = SyncPlanEntry.Contents(items: 2, excluded: 1)
    static let cases: [Case] = [
        Case("left only", entry(.leftOnly, left: .file), [.copyToRight, .deleteLeft]),
        Case("right only", entry(.rightOnly, right: .file), [.copyToLeft, .deleteRight]),
        Case("left newer", entry(.leftNewer, left: .file, right: .file), everything),
        Case("right newer", entry(.rightNewer, left: .file, right: .file), everything),
        Case("identical", entry(.identical, left: .file, right: .file), everything),
        Case("undetermined", entry(.differentUndetermined, left: .file, right: .file), everything),
        Case(
            "type mismatch",
            entry(.typeMismatch, left: .directory, right: .file, contents: .init(items: 2)), everything),
        Case(
            "folder whose contents are not known", entry(.typeMismatch, left: .directory, right: .file),
            [.copyToRight, .deleteRight]),
        Case(
            "folder with excluded items", entry(.typeMismatch, left: .directory, right: .file, contents: excluded),
            [.copyToRight, .deleteRight]),
        Case("case collision", entry(.caseCollision, left: .file, right: .file), everything),
        Case("unreadable", entry(.unreadable, left: .file, right: .file), []),
        Case("with an error", entry(.leftNewer, left: .file, right: .file, error: .timedOut), []),
        Case(
            "contains excluded", entry(.rightOnly, right: .directory, reason: .containsExcluded, contents: excluded),
            [.copyToLeft]),
        Case("name encoding", entry(.rightOnly, right: .file, reason: .nameEncoding), [.copyToLeft]),
        Case("links unsupported", entry(.leftOnly, left: .symlink, reason: .linksUnsupported), [.deleteLeft]),
        Case("not copyable", entry(.leftOnly, left: .other, reason: .notCopyable), [.deleteLeft]),
        Case("link target unknown", entry(.leftOnly, left: .symlink, reason: .linkTargetUnknown), [.deleteLeft]),
        Case("something else", entry(.leftOnly, left: .other), [.deleteLeft]),
        Case(
            "destination newer", entry(.rightNewer, left: .file, right: .file, reason: .destinationNewer), everything),
        Case(
            "destination was newer", entry(.rightNewer, left: .file, right: .file, reason: .destinationWasNewer),
            everything),
        Case(
            "order unclear", entry(.differentUndetermined, left: .file, right: .file, reason: .orderUnclear),
            everything),
    ]

    @Test(arguments: cases) func allowedActions(_ run: Case) {
        #expect(actions.filter { run.entry.allows($0) } == actions.filter { run.allowed.contains($0) || $0 == .skip })
    }

    @Test func countingADeletedFolderCountsWhatIsInIt() {
        let folder = entry(
            .rightOnly, right: .directory, action: .deleteRight,
            contents: .init(items: 4, bytes: 100))
        let counts = SyncPlan.Counts.counting([folder])
        #expect(counts == SyncPlan.Counts(delete: 5))
    }

    @Test func countingEachKind() {
        let entries = [
            entry(.identical, left: .file, right: .file),
            entry(.leftOnly, left: .file, action: .copyToRight),
            entry(.leftNewer, left: .file, right: .file, action: .copyToRight),
            entry(.typeMismatch, left: .file, right: .directory, action: .copyToRight, contents: .init(items: 2)),
            entry(.unreadable, left: .file, right: .file, isConflict: true),
            entry(.caseCollision, left: .file, right: .file, isConflict: true),
            entry(.rightOnly, right: .file, action: .deleteRight),
        ]
        var added = SyncPlan.Counts()
        for entry in entries { added.add(entry) }
        let expected = SyncPlan.Counts(
            copy: 2, update: 1, delete: 4, conflict: 1, identical: 1, error: 1, bytesToCopy: 30)
        #expect(added == expected)
        #expect(SyncPlan.Counts.counting(entries) == expected)
    }

    @Test func theCodesAreThoseOfThePlanAndTheWarnings() {
        #expect(
            PlanReason.allCases.map(\.rawValue) == [
                "destinationNewer", "destinationWasNewer", "orderUnclear", "containsExcluded", "nameEncoding",
                "linksUnsupported", "linkTargetUnknown", "notCopyable",
            ])
        #expect(
            SkipReason.allCases.map(\.rawValue) == [
                "changedSinceComparison", "excludedItemAppeared", "overrideRefused", "noTrash",
            ])
    }
}
