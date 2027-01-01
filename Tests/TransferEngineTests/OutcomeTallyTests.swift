import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private func item(
    _ state: JobItem.State, error: VFSError? = nil, warnings: [String] = [],
    verification: JobItem.Verification = .notRun
) -> JobItem {
    let place = Location(fileSystem: .local, path: .root)
    return JobItem(
        id: 1, jobID: JobID(), kind: .file, action: .copy, source: place, destination: place, size: 1,
        bytesDone: 0, state: state, lastError: error, conflict: nil, resultPath: nil, resultSnapshot: nil,
        wasServerSide: false, verification: verification, warnings: warnings, previousAttributes: nil)
}

private func tally(_ items: [JobItem]) -> OutcomeTally {
    var tally = OutcomeTally()
    for item in items { tally.add(item) }
    return tally
}

private func file(_ name: String) throws -> VFSPath {
    try VFSPath.root.appending(name)
}

@Suite(.tags(.unit))
struct Unit_Transfer_OutcomeTally {
    @Test func anEmptyTallySaysNothing() {
        #expect(OutcomeTally().summary == JobSummary(warned: 0, frequentErrors: [], warnings: []))
    }

    @Test func errorsAreGroupedByCaseAndTheFirstStandsForItsGroup() throws {
        let first = VFSError.notFound(try file("a"))
        let summary = tally([
            item(.failed, error: first),
            item(.failed, error: .notFound(try file("b"))),
            item(.failed, error: .unsupported(operation: "x")),
            item(.failed, error: .unsupported(operation: "y")),
            item(.failed, error: .unsupported(operation: "z")),
        ]).summary
        #expect(
            summary.frequentErrors == [
                .init(error: .unsupported(operation: "x"), count: 3), .init(error: first, count: 2),
            ])
    }

    @Test func otherErrorsAreGroupedByDomainAndCode() {
        let summary = tally([
            item(.failed, error: .other(domain: "A", code: 1, message: "one")),
            item(.failed, error: .other(domain: "A", code: 1, message: "two")),
            item(.failed, error: .other(domain: "A", code: 2, message: "one")),
            item(.failed, error: .other(domain: "B", code: 1, message: "one")),
        ]).summary
        #expect(summary.frequentErrors.map(\.count) == [2, 1, 1])
        #expect(summary.frequentErrors.first?.error == .other(domain: "A", code: 1, message: "one"))
    }

    @Test func atMostFiveGroupsInAnOrderThatDoesNotDependOnWhenTheyCame() {
        let errors: [VFSError] = [
            .connectionLost, .timedOut, .serverBusy(), .readOnly, .hostKeyRejected, .insufficientSpace,
        ]
        let forwards = tally(errors.map { item(.failed, error: $0) }).summary
        let backwards = tally(errors.reversed().map { item(.failed, error: $0) }).summary
        #expect(forwards.frequentErrors.count == 5)
        #expect(forwards == backwards)
        #expect(
            forwards.frequentErrors.map(\.error)
                == [.insufficientSpace, .readOnly, .hostKeyRejected, .connectionLost, .timedOut])
    }

    @Test func itemsThatHaveNotEndedOrWereCancelledAreIgnored() {
        let states: [JobItem.State] = [
            .pending, .running, .needsDecision, .awaitingChildren, .verifying, .paused, .waitingForConnection,
            .retryWait, .cancelled,
        ]
        for state in states {
            let ignored = item(state, error: .timedOut, warnings: ["w"], verification: .downgraded(reason: "r"))
            #expect(tally([ignored]) == OutcomeTally(), "\(state)")
            var other = tally([item(.failed, error: .timedOut)])
            let before = other
            other.remove(ignored)
            #expect(other == before, "\(state)")
        }
    }

    @Test func warnedItemsAreThoseWithAWarningOrAWeakerCheck() {
        let summary = tally([
            item(.done, warnings: ["b", "a", "b"]),
            item(.skipped, warnings: ["a"]),
            item(.done, verification: .downgraded(reason: "sizeUnknown")),
            item(.done, verification: .passed),
            item(.skipped),
            item(.failed, error: .timedOut, warnings: ["failedOnly"], verification: .downgraded(reason: "no")),
        ]).summary
        #expect(summary.warned == 3)
        #expect(summary.warnings == ["a", "b", "sizeUnknown"])
    }

    @Test func removingWhatWasAddedGivesAnEqualTally() throws {
        var subject = tally([
            item(.failed, error: .notFound(try file("a"))), item(.done, warnings: ["a"]),
        ])
        let before = subject
        let added = [
            item(.failed, error: .notFound(try file("b"))),
            item(.failed, error: .timedOut),
            item(.failed),
            item(.done, warnings: ["a", "b"], verification: .downgraded(reason: "r")),
            item(.skipped, warnings: ["c"]),
        ]
        for item in added { subject.add(item) }
        #expect(subject != before)
        for item in added { subject.remove(item) }
        #expect(subject == before)
    }

    @Test func anExpansionErrorAloneGivesOneEntry() {
        var subject = OutcomeTally()
        subject.addExpansionError(.authenticationFailed(reason: "r"))
        #expect(
            subject.summary
                == JobSummary(
                    warned: 0, frequentErrors: [.init(error: .authenticationFailed(reason: "r"), count: 1)],
                    warnings: []))
    }
}
