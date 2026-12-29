import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import SyncEngine

@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Sync_Rules {
    typealias Difference = SyncPlanEntry.Difference
    typealias Action = SyncPlanEntry.Action

    // MARK: - The table of 18.3 step 7

    /// One run of a mode. `destination` is nil for two-way.
    struct Run: Sendable, CustomTestStringConvertible {
        var mode: SyncSpec.Mode
        var direction: SyncSpec.Direction
        var destination: ModeRules.Side? {
            mode == .twoWay ? nil : direction == .leftToRight ? .right : .left
        }
        var testDescription: String { "\(mode.rawValue) \(direction.rawValue)" }

        static let all: [Run] = [SyncSpec.Mode.oneWay, .twoWay, .mirror].flatMap { mode in
            [SyncSpec.Direction.leftToRight, .rightToLeft].map { Run(mode: mode, direction: $0) }
        }

        func rules(left: Capabilities = .inMemoryDefault, right: Capabilities = .inMemoryDefault) -> ModeRules {
            ModeRules(spec: spec(mode, direction), left: left, right: right)
        }
    }

    struct Outcome: Equatable, Sendable {
        var action: Action
        var reason: PlanReason?
        var isConflict = false

        static let skip = Outcome(action: .skip)
        static let conflict = Outcome(action: .skip, isConflict: true)
        static func copy(to side: ModeRules.Side, _ reason: PlanReason? = nil) -> Outcome {
            Outcome(action: side == .right ? .copyToRight : .copyToLeft, reason: reason)
        }
        static func delete(_ side: ModeRules.Side) -> Outcome {
            Outcome(action: side == .right ? .deleteRight : .deleteLeft)
        }
    }

    static func outcome(
        _ rules: ModeRules, _ entry: SyncPlanEntry, obstacle: PlanReason? = nil
    ) -> Outcome {
        var entry = entry
        // What was there before does not count.
        entry.action = .deleteLeft
        entry.reason = "stale"
        entry.isConflict.toggle()
        rules.decide(&entry, obstacle: obstacle)
        #expect(entry.reason.isEmpty || PlanReason(rawValue: entry.reason) != nil)
        return Outcome(action: entry.action, reason: PlanReason(rawValue: entry.reason), isConflict: entry.isConflict)
    }

    @Test(arguments: Run.all) func table(run: Run) {
        let rules = run.rules()
        func check(_ entry: SyncPlanEntry, _ expected: Outcome, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(
                Self.outcome(rules, entry) == expected, "\(entry.difference.rawValue)", sourceLocation: sourceLocation)
        }
        let leftOnly = entry(.leftOnly, left: item(), right: nil)
        let rightOnly = entry(.rightOnly, left: nil, right: item())
        let leftNewer = entry(.leftNewer)
        let rightNewer = entry(.rightNewer)
        let undetermined = entry(.differentUndetermined)
        let mismatch = entry(.typeMismatch, left: item(), right: item(.directory))
        check(entry(.identical), .skip)
        check(entry(.caseCollision), .conflict)
        check(entry(.unreadable), .conflict)

        guard let destination = run.destination else {
            check(leftOnly, .copy(to: .right))
            check(rightOnly, .copy(to: .left))
            check(leftNewer, .copy(to: .right))
            check(rightNewer, .copy(to: .left))
            check(undetermined, Outcome(action: .skip, reason: .orderUnclear, isConflict: true))
            check(mismatch, .conflict)
            return
        }
        let isRight = destination == .right
        let sourceOnly = isRight ? leftOnly : rightOnly
        let destinationOnly = isRight ? rightOnly : leftOnly
        let sourceNewer = isRight ? leftNewer : rightNewer
        let destinationNewer = isRight ? rightNewer : leftNewer
        check(sourceOnly, .copy(to: destination))
        check(sourceNewer, .copy(to: destination))
        if run.mode == .mirror {
            check(destinationOnly, .delete(destination))
            check(destinationNewer, .copy(to: destination, .destinationWasNewer))
            check(undetermined, .copy(to: destination, .orderUnclear))
            check(mismatch, .copy(to: destination))
        } else {
            check(destinationOnly, .skip)
            check(destinationNewer, Outcome(action: .skip, reason: .destinationNewer))
            check(undetermined, Outcome(action: .skip, reason: .orderUnclear, isConflict: true))
            check(mismatch, .conflict)
        }
    }

    @Test(arguments: Run.all) func theSideThatIsDeletedFrom(run: Run) {
        #expect(run.rules().destination == run.destination)
        #expect(run.rules().deletingSide == (run.mode == .mirror ? run.destination : nil))
    }

    @Test(arguments: Run.all, [Difference.caseCollision, .unreadable])
    func nothingHappensToCollisionsAndUnreadableItems(run: Run, difference: Difference) {
        let pairs: [(Entry?, Entry?)] = [
            (item(), item()), (item(), nil), (nil, item()), (item(.directory), item()), (nil, item(.directory)),
        ]
        for (left, right) in pairs {
            for obstacle in [nil, PlanReason.containsExcluded, .nameEncoding] {
                let entry = entry(difference, left: left, right: right)
                #expect(Self.outcome(run.rules(), entry, obstacle: obstacle) == .conflict)
            }
        }
    }

    @Test(arguments: Run.all, [PlanReason.containsExcluded, .nameEncoding])
    func obstacles(run: Run, obstacle: PlanReason) {
        let rules = run.rules()
        let entries = [
            entry(.leftOnly, left: item(.directory), right: nil),
            entry(.rightOnly, left: nil, right: item(.directory)),
            entry(.typeMismatch, left: item(), right: item(.directory)),
            entry(.typeMismatch, left: item(.directory), right: item()),
            entry(.leftNewer), entry(.rightNewer), entry(.differentUndetermined), entry(.identical),
        ]
        for entry in entries {
            let without = Self.outcome(rules, entry)
            let with = Self.outcome(rules, entry, obstacle: obstacle)
            // Only what Mirror would delete is held back.
            let deletes =
                run.mode == .mirror
                && (without.action == .deleteLeft || without.action == .deleteRight
                    || entry.difference == .typeMismatch)
            let held = Outcome(action: .skip, reason: obstacle, isConflict: obstacle == .nameEncoding)
            let heldMismatch = Outcome(action: .skip, reason: obstacle, isConflict: true)
            #expect(with == (deletes ? (entry.difference == .typeMismatch ? heldMismatch : held) : without))
        }
    }

    // MARK: - What cannot be copied

    static let noLinks: Capabilities = {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.symlinks = false
        return capabilities
    }()

    @Test(arguments: Run.all) func aLinkToASideWithoutLinks(run: Run) {
        let rules = run.rules(left: Self.noLinks, right: Self.noLinks)
        let link = item(.symlink, target: "a")
        let skipped = Outcome(action: .skip, reason: .linksUnsupported)
        for entry in [entry(.leftOnly, left: link, right: nil), entry(.rightOnly, left: nil, right: link)] {
            let isSource = run.destination.map { ($0 == .right) == (entry.difference == .leftOnly) } ?? true
            let expected: Outcome =
                isSource
                ? skipped
                : run.mode == .mirror ? .delete(run.destination == .right ? .right : .left) : .skip
            #expect(Self.outcome(rules, entry) == expected)
        }
        // Nothing is deleted to make room for a link that cannot be made.
        for entry in [
            entry(.typeMismatch, left: link, right: item()), entry(.typeMismatch, left: item(), right: link),
        ] {
            let outcome = Self.outcome(rules, entry)
            #expect(outcome.action != .deleteLeft && outcome.action != .deleteRight)
            let sourceIsLink = (run.destination == .right) == (entry.left?.kind == .symlink)
            if run.mode != .mirror {
                #expect(outcome == .conflict)
            } else if sourceIsLink {
                #expect(outcome == skipped)
            } else {
                #expect(outcome == .copy(to: run.destination == .right ? .right : .left))
            }
        }
    }

    @Test func onlyTheReceivingSideMatters() {
        let rules = Run(mode: .oneWay, direction: .leftToRight).rules(left: Self.noLinks)
        let entry = entry(.leftOnly, left: item(.symlink, target: "a"), right: nil)
        #expect(Self.outcome(rules, entry) == .copy(to: .right))
    }

    @Test(arguments: Run.all) func devicesAndSocketsAreNotCopied(run: Run) {
        let rules = run.rules()
        let skipped = Outcome(action: .skip, reason: .notCopyable)
        for side in [ModeRules.Side.left, .right] {
            let other = item(.other)
            let only =
                side == .left
                ? entry(.leftOnly, left: other, right: nil) : entry(.rightOnly, left: nil, right: other)
            let mismatch =
                side == .left
                ? entry(.typeMismatch, left: other, right: item(.directory))
                : entry(.typeMismatch, left: item(.directory), right: other)
            if run.destination == nil {
                #expect(Self.outcome(rules, only) == skipped)
                #expect(Self.outcome(rules, mismatch) == .conflict)
            } else if side != run.destination {
                #expect(Self.outcome(rules, only) == skipped)
                #expect(Self.outcome(rules, mismatch) == (run.mode == .mirror ? skipped : .conflict))
            }
        }
    }

    @Test(arguments: Run.all, [String?.none, "a\u{FFFD}b"])
    func aLinkWithAnUnknownTargetReplacesNothing(run: Run, target: String?) {
        let rules = run.rules()
        let link = item(.symlink, target: target)
        let mismatch =
            run.destination == .left
            ? entry(.typeMismatch, left: item(), right: link) : entry(.typeMismatch, left: link, right: item())
        let expected: Outcome =
            run.mode == .mirror
            ? Outcome(action: .skip, reason: .linkTargetUnknown, isConflict: true) : .conflict
        #expect(Self.outcome(rules, mismatch) == expected)
        // Without a deletion before it, a copy that fails loses nothing.
        let only = entry(.leftOnly, left: link, right: nil)
        if run.destination != .left { #expect(Self.outcome(rules, only) == .copy(to: .right)) }
    }

    // MARK: - How two files differ

    @Test func sizesAndChecksums() {
        let both = makeComparison(by: .sizeOnly)
        #expect(both.difference(item(size: 2), item(size: 2, time(noon + 9_999)), hasSameChecksum: nil) == .identical)
        #expect(both.difference(item(size: 2, time(noon + 100)), item(size: 3), hasSameChecksum: nil) == .leftNewer)
        for comparison in [makeComparison(), both] {
            let unknown = item(size: nil)
            #expect(comparison.difference(unknown, unknown, hasSameChecksum: nil) == .differentUndetermined)
            #expect(comparison.difference(item(size: nil), item(), hasSameChecksum: nil) == .differentUndetermined)
        }
        let checksum = makeComparison(by: .checksum)
        #expect(checksum.difference(item(size: nil), item(size: 9, time(0)), hasSameChecksum: true) == .identical)
        #expect(checksum.difference(item(), item(), hasSameChecksum: false) == .differentUndetermined)
        #expect(checksum.difference(item(time(noon + 100)), item(), hasSameChecksum: false) == .leftNewer)
        #expect(checksum.difference(item(), item(time(noon + 100)), hasSameChecksum: false) == .rightNewer)
        #expect(checksum.difference(item(), item(), hasSameChecksum: nil) != .identical)
    }

    /// The destination cannot set times, or they are not preserved; the sizes are equal.
    @Test(arguments: Run.all, [true, false])
    func aDestinationThatKeepsNoTimes(run: Run, preserveModified: Bool) {
        let keeps = !preserveModified
        let destination = run.destination ?? .right
        let comparison = makeComparison(
            run, preserveModified: preserveModified, leftKeeps: destination == .right || keeps,
            rightKeeps: destination == .left || keeps)
        let source = item(time(noon))
        func difference(_ modified: Timestamp?) -> Difference {
            let other = item(modified)
            return destination == .right
                ? comparison.difference(source, other, hasSameChecksum: nil)
                : comparison.difference(other, source, hasSameChecksum: nil)
        }
        let later = difference(time(noon + 600))
        let equal = difference(time(noon + 1))
        let earlier = difference(time(noon - 600))
        let missing = difference(nil)
        let unclear = difference(time(noon + 47 * 60, zoneKnown: false))
        #expect(equal == .identical)
        #expect(later == .identical)
        if run.destination == nil {
            // Two-way cannot tell at all with such a side.
            #expect(earlier == .identical && missing == .identical && unclear == .identical)
        } else {
            #expect(earlier == (destination == .right ? .leftNewer : .rightNewer))
            #expect(missing == .differentUndetermined)
            #expect(unclear == .differentUndetermined)
        }
    }

    @Test func eitherWayOfSettingTimesKeepsThem() {
        for (setModified, onWrite) in [(true, false), (false, true)] {
            var capabilities = Capabilities.inMemoryDefault
            capabilities.setModified = setModified
            capabilities.setModifiedOnWrite = onWrite
            let comparison = FileComparison(
                spec: spec(.oneWay, .leftToRight), left: capabilities, right: capabilities)
            #expect(comparison.difference(item(), item(time(noon + 600)), hasSameChecksum: nil) == .rightNewer)
        }
    }

    @Test("Between local folders a copy keeps the date with the option off too", arguments: Run.all)
    func localFoldersKeepTimes(run: Run) {
        let comparison = FileComparison(
            spec: spec(run.mode, run.direction, preserveModified: false, with: .local), left: .inMemoryDefault,
            right: .inMemoryDefault)
        #expect(comparison.difference(item(), item(time(noon + 600)), hasSameChecksum: nil) == .rightNewer)
        #expect(comparison.difference(item(time(noon + 600)), item(), hasSameChecksum: nil) == .leftNewer)
    }

    /// Decision 9.
    @Test(arguments: Run.all) func aSourceWithoutATime(run: Run) {
        let destination = run.destination ?? .right
        for destinationKeeps in [true, false] {
            let comparison = makeComparison(
                run, leftKeeps: destination == .left ? destinationKeeps : true,
                rightKeeps: destination == .right ? destinationKeeps : true)
            let (source, other) = (item(nil), item())
            let difference =
                destination == .right
                ? comparison.difference(source, other, hasSameChecksum: nil)
                : comparison.difference(other, source, hasSameChecksum: nil)
            let isIdentical = run.destination == nil && !destinationKeeps
            #expect(difference == (isIdentical ? .identical : .differentUndetermined))
        }
    }

    /// Decision 9.
    @Test(arguments: Run.all, [true, false])
    func aSourceWithoutAZone(run: Run, destinationKeeps: Bool) {
        let destination = run.destination ?? .right
        let comparison = makeComparison(
            run, leftKeeps: destination == .left ? destinationKeeps : true,
            rightKeeps: destination == .right ? destinationKeeps : true)
        func difference(hours: Int64) -> Difference {
            let source = item(time(noon, zoneKnown: false))
            let other = item(time(noon + hours * 3600))
            return destination == .right
                ? comparison.difference(source, other, hasSameChecksum: nil)
                : comparison.difference(other, source, hasSameChecksum: nil)
        }
        #expect(difference(hours: 13) == .identical)
        let destinationNewer: Difference = destination == .right ? .rightNewer : .leftNewer
        #expect(difference(hours: 15) == (destinationKeeps ? destinationNewer : .identical))
    }

    @Test func sixtySecondsInTwoWay() {
        let comparison = makeComparison(mode: .twoWay, rightKeeps: false)
        func difference(_ seconds: Int64) -> Difference {
            comparison.difference(item(size: 1), item(size: 2, time(noon + seconds)), hasSameChecksum: nil)
        }
        #expect(difference(59) == .differentUndetermined)
        #expect(difference(-59) == .differentUndetermined)
        #expect(difference(60) == .rightNewer)
        #expect(difference(-60) == .leftNewer)
        let exact = makeComparison(mode: .twoWay)
        #expect(exact.difference(item(size: 1), item(size: 2, time(noon + 59)), hasSameChecksum: nil) == .rightNewer)
        let oneWay = makeComparison(rightKeeps: false)
        #expect(oneWay.difference(item(size: 1), item(size: 2, time(noon + 59)), hasSameChecksum: nil) == .rightNewer)
    }

    static let halfHours: [(Int64, Bool)] = [
        (1_800, true), (3_600, true), (50_400, true), (52_200, false), (2_820, false),
    ]

    @Test(arguments: Unit_Sync_Rules.halfHours)
    func wholeHalfHoursWithAnUnknownZone(seconds: Int64, isOffset: Bool) {
        let comparison = makeComparison()
        for sign: Int64 in [1, -1] {
            let later = time(noon + sign * seconds, zoneKnown: false)
            #expect((comparison.difference(item(), item(later), hasSameChecksum: nil) == .identical) == isOffset)
            #expect((comparison.difference(item(later), item(), hasSameChecksum: nil) == .identical) == isOffset)
            // With both zones known it is a real difference.
            let known = item(time(noon + sign * seconds))
            #expect(comparison.difference(item(), known, hasSameChecksum: nil) != .identical)
            // Other sizes: the order of 9.7.
            #expect(comparison.difference(item(), item(size: 2, later), hasSameChecksum: nil) != .identical)
        }
    }

    @Test func halfHoursWithinTheTolerance() {
        let comparison = makeComparison()
        func isIdentical(_ seconds: Int64, _ precision: Timestamp.Precision) -> Bool {
            let other = item(time(noon + seconds, precision, zoneKnown: false))
            return comparison.difference(item(), other, hasSameChecksum: nil) == .identical
        }
        #expect(isIdentical(3600 + 2, .second))
        #expect(isIdentical(3600 - 2, .second))
        #expect(!isIdentical(3600 + 3, .second))
        #expect(isIdentical(3600 + 60, .minute))
        #expect(isIdentical(3600 - 60, .minute))
        #expect(!isIdentical(3600 + 61, .minute))
        #expect(isIdentical(14 * 3600 + 60, .minute))
        #expect(!isIdentical(14 * 3600 + 61, .minute))
        #expect(!isIdentical(47 * 60, .minute))
    }

    @Test func preciseTimes() {
        let comparison = makeComparison()
        let coarse = item(time(noon, .minute))
        #expect(comparison.needsPreciseTimes(coarse, item(time(noon + 30))))
        #expect(comparison.needsPreciseTimes(item(time(noon + 30)), coarse))
        #expect(comparison.needsPreciseTimes(item(time(noon, .day)), item(time(noon + 3000))))
        #expect(!comparison.needsPreciseTimes(coarse, item(time(noon + 2))))
        #expect(!comparison.needsPreciseTimes(coarse, item(time(noon + 61))))
        #expect(!comparison.needsPreciseTimes(item(), item(time(noon + 2))))
        #expect(!comparison.needsPreciseTimes(coarse, item(size: 2, time(noon + 30))))
        #expect(!comparison.needsPreciseTimes(item(size: nil, time(noon, .minute)), item(size: nil, time(noon + 30))))
        #expect(!comparison.needsPreciseTimes(coarse, item(nil)))
        #expect(!comparison.needsPreciseTimes(item(nil), coarse))
        #expect(!makeComparison(by: .sizeOnly).needsPreciseTimes(coarse, item(time(noon + 30))))
        #expect(!makeComparison(by: .checksum).needsPreciseTimes(coarse, item(time(noon + 30))))
        let twoWay = makeComparison(mode: .twoWay, leftKeeps: false)
        #expect(!twoWay.needsPreciseTimes(coarse, item(time(noon + 30))))
        #expect(makeComparison(mode: .twoWay).needsPreciseTimes(coarse, item(time(noon + 30))))
    }

    @Test func extremeTimesAndSizes() {
        let first = Timestamp(seconds: .min, nanoseconds: .min, precision: .day, zoneKnown: false)
        let last = Timestamp(seconds: .max, nanoseconds: .max, precision: .minute, zoneKnown: false)
        for comparison in [
            makeComparison(), makeComparison(mode: .twoWay, rightKeeps: false), makeComparison(rightKeeps: false),
        ] {
            let (old, new) = (item(size: .max, first), item(size: .max, last))
            #expect(comparison.difference(old, new, hasSameChecksum: nil) != .leftNewer)
            #expect(comparison.difference(new, item(size: 0, first), hasSameChecksum: nil) == .leftNewer)
            #expect(!comparison.needsPreciseTimes(item(first), item(last)))
        }
    }

    // MARK: - Counts

    @Test func counts() {
        let folder = SyncPlanEntry.Contents(items: 3, bytes: 100)
        func made(
            _ difference: Difference, _ action: Action, _ left: Entry?, _ right: Entry?,
            _ contents: SyncPlanEntry.Contents? = nil, isConflict: Bool = false
        ) -> SyncPlanEntry {
            var made = entry(difference, left: left, right: right)
            (made.action, made.contents, made.isConflict) = (action, contents, isConflict)
            return made
        }
        let counts = SyncPlan.Counts.counting([
            made(.identical, .skip, item(), item()),
            made(.caseCollision, .skip, item(), item(), isConflict: true),
            made(.differentUndetermined, .skip, item(), item(), isConflict: true),
            made(.unreadable, .skip, item(), item(), isConflict: true),
            made(.rightNewer, .skip, item(), item()),
            made(.leftOnly, .copyToRight, item(size: 7), nil),
            made(.rightOnly, .copyToLeft, nil, item(.directory), folder),
            made(.rightOnly, .deleteRight, nil, item(size: 1000)),
            made(.leftOnly, .deleteLeft, item(.directory), nil, folder),
            made(.leftNewer, .copyToRight, item(size: 11), item(size: 5000)),
            made(.rightNewer, .copyToLeft, item(size: 5000), item(size: 13)),
            // A directory gives way to a file: four deleted, one copied.
            made(.typeMismatch, .copyToRight, item(size: 17), item(.directory), folder),
            // A file gives way to a directory: one deleted, four copied.
            made(.typeMismatch, .copyToRight, item(.directory), item(size: 5000), folder),
            made(.leftOnly, .copyToRight, item(.symlink, size: 40, target: "a"), nil),
        ])
        #expect(
            counts
                == SyncPlan.Counts(
                    copy: 11, update: 2, delete: 10, conflict: 2, identical: 1, error: 1, bytesToCopy: 248))
    }

    @Test func countsDoNotOverflow() {
        var huge = entry(.leftOnly, left: item(.directory), right: nil)
        huge.action = .copyToRight
        huge.contents = SyncPlanEntry.Contents(items: .max, bytes: .max)
        var removed = huge
        removed.action = .deleteLeft
        let counts = SyncPlan.Counts.counting([huge, huge, removed, removed])
        #expect(counts.copy == .max && counts.delete == .max && counts.bytesToCopy == .max)
    }
}

private func spec(
    _ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction, by compareBy: SyncSpec.Comparison = .sizeAndModified,
    preserveModified: Bool = true, with other: FileSystemID = .connection(UUID())
) -> SyncSpec {
    SyncSpec(
        left: Location(fileSystem: .local, path: .root), right: Location(fileSystem: other, path: .root),
        mode: mode, direction: direction, compareBy: compareBy, preserveModified: preserveModified)
}

private func makeComparison(
    mode: SyncSpec.Mode = .oneWay, direction: SyncSpec.Direction = .leftToRight,
    by compareBy: SyncSpec.Comparison = .sizeAndModified, preserveModified: Bool = true, leftKeeps: Bool = true,
    rightKeeps: Bool = true
) -> FileComparison {
    func capabilities(_ keeps: Bool) -> Capabilities {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.setModified = keeps
        capabilities.setModifiedOnWrite = keeps
        return capabilities
    }
    return FileComparison(
        spec: spec(mode, direction, by: compareBy, preserveModified: preserveModified),
        left: capabilities(leftKeeps), right: capabilities(rightKeeps))
}

private func makeComparison(
    _ run: Unit_Sync_Rules.Run, preserveModified: Bool = true, leftKeeps: Bool = true, rightKeeps: Bool = true
) -> FileComparison {
    makeComparison(
        mode: run.mode, direction: run.direction, preserveModified: preserveModified, leftKeeps: leftKeeps,
        rightKeeps: rightKeeps)
}

private func item(
    _ kind: Entry.Kind, size: UInt64? = 1, _ modified: Timestamp? = time(noon), target: String? = nil
) -> Entry {
    Entry(
        name: FileName(raw: Data("a".utf8)), kind: kind, size: size, modified: modified, symlinkTarget: target,
        isHidden: false, backendSpecific: [:])
}

private func item(size: UInt64? = 1, _ modified: Timestamp? = time(noon)) -> Entry {
    item(.file, size: size, modified)
}

private func entry(
    _ difference: SyncPlanEntry.Difference, left: Entry? = item(), right: Entry? = item()
) -> SyncPlanEntry {
    SyncPlanEntry(
        index: 0, relativePath: [FileName(raw: Data("a".utf8))], kind: left?.kind ?? right?.kind ?? .file,
        left: left, right: right, difference: difference, action: .skip, isConflict: false)
}
