import EngineProtocol
import TestSupport
import Testing
import TransferEngine
import VFS

// The tables of transfers.md sections 9.1 to 9.5, transcribed by hand.

private let kinds: [ConflictKind] = [
    .fileExists, .directoryExists, .typeMismatch, .caseCollision, .partialExists, .remoteChanged,
]
private let policies: [ConflictPolicy] = [.ask, .skip, .overwrite, .overwriteIfNewer, .keepBoth, .resume]
private let orders: [TimeOrder] = [.older, .equal, .newer, .undetermined]
private let allDecisions: [ConflictDecision] = [
    .skip, .replace, .replaceIfNewer, .keepBoth, .merge, .replaceFolder, .resume, .startOver, .stop,
]

/// What `resolveConflict` accepts (section 9.2).
private let offered: [ConflictKind: Set<ConflictDecision>] = [
    .fileExists: [.skip, .keepBoth, .replace, .replaceIfNewer, .stop],
    .directoryExists: [.skip, .keepBoth, .merge, .replaceFolder, .stop],
    .typeMismatch: [.skip, .keepBoth, .replace, .stop],
    .caseCollision: [.skip, .keepBoth, .stop],
    .partialExists: [.skip, .startOver, .resume, .stop],
    .remoteChanged: [.replace, .skip, .stop],
]

/// The action by policy alone, for a source of a newer date, of an older or equal one and of an unclear one.
private struct PolicyRow: Sendable, CustomTestStringConvertible {
    let kind: ConflictKind
    let isTopLevel: Bool
    let policy: ConflictPolicy
    let newer: ConflictAction
    let notNewer: ConflictAction
    let unclear: ConflictAction

    var testDescription: String { "\(kind) \(isTopLevel ? "top level" : "below") under \(policy)" }

    init(
        _ kind: ConflictKind, _ isTopLevel: Bool, _ policy: ConflictPolicy, _ newer: ConflictAction,
        _ notNewer: ConflictAction, _ unclear: ConflictAction
    ) {
        self.kind = kind
        self.isTopLevel = isTopLevel
        self.policy = policy
        self.newer = newer
        self.notNewer = notNewer
        self.unclear = unclear
    }

    /// The date does not matter.
    init(_ kind: ConflictKind, _ isTopLevel: Bool, _ policy: ConflictPolicy, _ action: ConflictAction) {
        self.init(kind, isTopLevel, policy, action, action, action)
    }
}

private func rows(_ kind: ConflictKind, _ isTopLevel: Bool, _ actions: [ConflictAction]) -> [PolicyRow] {
    zip(policies, actions).map { PolicyRow(kind, isTopLevel, $0, $1) }
}

// The actions are listed in the order of `policies`: ask, skip, overwrite, overwriteIfNewer, keepBoth, resume.
private let fileRows: [PolicyRow] = [true, false].flatMap { top -> [PolicyRow] in
    [
        PolicyRow(.fileExists, top, .ask, .ask),
        PolicyRow(.fileExists, top, .skip, .skip),
        PolicyRow(.fileExists, top, .overwrite, .replace),
        PolicyRow(.fileExists, top, .overwriteIfNewer, .replace, .skip, .skipUnclearDate),
        PolicyRow(.fileExists, top, .keepBoth, .keepBoth),
        PolicyRow(.fileExists, top, .resume, .resume),
    ]
}

private let folderRows: [PolicyRow] = [
    rows(.directoryExists, true, [.ask, .skip, .merge, .merge, .keepBoth, .ask]),
    rows(.directoryExists, false, [.merge, .skip, .merge, .merge, .keepBoth, .merge]),
].flatMap { $0 }

private let otherRows: [PolicyRow] = [true, false].flatMap { top -> [PolicyRow] in
    let neverReplaced: [ConflictAction] = [.ask, .skip, .ask, .ask, .keepBoth, .ask]
    let alwaysAsked: [ConflictAction] = [.ask, .ask, .ask, .ask, .ask, .ask]
    return [
        rows(.typeMismatch, top, neverReplaced),
        rows(.caseCollision, top, neverReplaced),
        rows(.partialExists, top, alwaysAsked),
        rows(.remoteChanged, top, alwaysAsked),
    ].flatMap { $0 }
}

private let policyRows: [PolicyRow] = [fileRows, folderRows, otherRows].flatMap { $0 }

private func action(
    _ kind: ConflictKind, _ policy: ConflictPolicy, decision: ConflictDecision? = nil,
    remembered: ConflictDecision? = nil, isTopLevel: Bool = true, order: TimeOrder = .newer
) -> ConflictAction {
    ConflictRules.action(
        for: kind, policy: policy, decision: decision, remembered: remembered, isTopLevel: isTopLevel, order: order)
}

/// What a decision or a remembered choice does, with a source that is newer. Stop cancels the job, so nothing is done
/// to the item: it stays a question.
private let chosen: [ConflictDecision: ConflictAction] = [
    .skip: .skip, .replace: .replace, .replaceIfNewer: .replace, .keepBoth: .keepBoth, .merge: .merge,
    .replaceFolder: .replaceFolder, .startOver: .startOver, .resume: .resume, .stop: .ask,
]

@Suite(.tags(.unit))
struct Unit_Transfer_ConflictsRules {
    @Test func theKindFollowsFromWhatArrivesAndWhatIsThere() {
        let table: [(JobItem.Kind, Entry.Kind, ConflictKind)] = [
            (.file, .file, .fileExists),
            (.file, .symlink, .fileExists),  // also a link to a folder
            (.file, .directory, .typeMismatch),
            (.file, .other, .typeMismatch),
            (.symlink, .file, .fileExists),
            (.symlink, .symlink, .fileExists),
            (.symlink, .directory, .typeMismatch),
            (.symlink, .other, .typeMismatch),
            (.directory, .directory, .directoryExists),
            (.directory, .file, .typeMismatch),
            (.directory, .symlink, .typeMismatch),
            (.directory, .other, .typeMismatch),
        ]
        for (source, existing, expected) in table {
            #expect(
                ConflictRules.kind(of: source, onto: existing, collides: false) == expected,
                "\(source) onto \(existing)")
            #expect(
                ConflictRules.kind(of: source, onto: existing, collides: true) == .caseCollision,
                "\(source) onto \(existing)")
        }
    }

    @Test(arguments: kinds)
    func theAcceptedDecisionsAreThoseOfTheSheet(kind: ConflictKind) {
        #expect(ConflictRules.decisions(for: kind) == offered[kind])
    }

    @Test(arguments: policyRows)
    private func withoutAChoiceThePolicyDecides(row: PolicyRow) {
        let expected: [TimeOrder: ConflictAction] = [
            .older: row.notNewer, .equal: row.notNewer, .newer: row.newer, .undetermined: row.unclear,
        ]
        for order in orders {
            #expect(
                action(row.kind, row.policy, isTopLevel: row.isTopLevel, order: order) == expected[order], "\(order)")
        }
    }

    @Test(arguments: kinds)
    func theDecisionBeatsTheRememberedChoiceAndThePolicy(kind: ConflictKind) throws {
        for decision in try #require(offered[kind]) {
            for policy in policies {
                for remembered in [ConflictDecision?.none] + allDecisions {
                    for isTopLevel in [true, false] {
                        #expect(
                            action(
                                kind, policy, decision: decision, remembered: remembered, isTopLevel: isTopLevel)
                                == chosen[decision],
                            "\(decision), remembered \(String(describing: remembered)), under \(policy)")
                    }
                }
            }
        }
    }

    @Test(arguments: kinds)
    func theRememberedChoiceBeatsThePolicy(kind: ConflictKind) throws {
        // Below the top level a folder does not look at what was remembered.
        let levels = kind == .directoryExists ? [true] : [true, false]
        for remembered in try #require(offered[kind]) {
            for policy in policies {
                for isTopLevel in levels {
                    #expect(
                        action(kind, policy, remembered: remembered, isTopLevel: isTopLevel) == chosen[remembered],
                        "remembered \(remembered) under \(policy)")
                }
            }
        }
    }

    @Test(arguments: policyRows)
    private func aChoiceThatIsNotOfferedForTheKindCountsAsNone(row: PolicyRow) throws {
        let valid = try #require(offered[row.kind])
        for other in allDecisions where !valid.contains(other) {
            let context: Comment = "\(other)"
            #expect(action(row.kind, row.policy, decision: other, isTopLevel: row.isTopLevel) == row.newer, context)
            #expect(action(row.kind, row.policy, remembered: other, isTopLevel: row.isTopLevel) == row.newer, context)
        }
    }

    @Test func anInvalidDecisionLeavesTheRememberedChoice() {
        #expect(action(.fileExists, .overwrite, decision: .merge, remembered: .skip) == .skip)
    }

    @Test func aRememberedChoiceDoesNotDecideFoldersBelowTheTopLevel() {
        for remembered in allDecisions {
            #expect(action(.directoryExists, .ask, remembered: remembered, isTopLevel: false) == .merge)
            #expect(action(.directoryExists, .skip, remembered: remembered, isTopLevel: false) == .skip)
        }
    }

    @Test func replaceIfNewerReplacesOnlyANewerSource() {
        let table: [(TimeOrder, ConflictAction)] = [
            (.older, .skip), (.equal, .skip), (.newer, .replace), (.undetermined, .skipUnclearDate),
        ]
        for (order, expected) in table {
            #expect(action(.fileExists, .ask, decision: .replaceIfNewer, order: order) == expected, "\(order)")
            #expect(action(.fileExists, .overwrite, remembered: .replaceIfNewer, order: order) == expected, "\(order)")
        }
    }
}
