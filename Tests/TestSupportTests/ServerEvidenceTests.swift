import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ServerEvidence {
    private struct Failure: Error, Equatable {}

    /// What the trait with two fake collectors did around one body.
    private struct Observed {
        let read = Recorder<String>()
        let attached = Recorder<String>()
        /// The issues as a trait outside it receives them; they stop there, so that they do not fail this test.
        let issues = Recorder<String>()
    }

    private func run(
        failingCollector: Bool = false, _ body: @escaping @Sendable () async throws -> Void
    ) async throws -> (observed: Observed, error: (any Error)?) {
        let observed = Observed()
        let read = observed.read
        let attached = observed.attached
        let issues = observed.issues
        let collectors = ["first", "second"].map { name -> ServerEvidenceTrait.Collector in
            (
                name,
                {
                    try Task.checkCancellation()
                    read.append(name)
                    if failingCollector && name == "first" { throw Failure() }
                    return Data("content of \(name)".utf8)
                }
            )
        }
        let trait = ServerEvidenceTrait(collectors: collectors) { content, name in
            attached.append("\(name): \(String(decoding: content, as: UTF8.self))")
        }
        #expect(trait.isRecursive)
        let outer: IssueHandlingTrait = .compactMapIssues { issue in
            issues.append(issue.comments.map(\.rawValue).joined())
            return nil
        }
        let test = try #require(Test.current)
        let thrown = Recorder<any Error>()
        try await outer.provideScope(for: test, testCase: nil) {
            do {
                try await trait.provideScope(for: test, testCase: nil, performing: body)
            } catch {
                thrown.append(error)
            }
        }
        return (observed, thrown.values.first)
    }

    private static let both = ["first: content of first", "second: content of second"]

    @Test func aRecordedIssueIsPassedOnAndTheEvidenceAttached() async throws {
        let (observed, error) = try await run {
            Issue.record("recorded by the body")
            Issue.record("another one")
        }
        #expect(error == nil)
        #expect(observed.issues.values == ["recorded by the body", "another one"])
        #expect(observed.read.values == ["first", "second"])
        #expect(observed.attached.values == Self.both)
    }

    @Test func aThrownErrorIsThrownAgainAndTheEvidenceAttached() async throws {
        let (observed, error) = try await run { throw Failure() }
        #expect(error as? Failure == Failure())
        #expect(observed.attached.values == Self.both)
    }

    @Test func aCancelledTestStillHasItsEvidenceRead() async throws {
        let observed = Recorder<[String]>()
        // A task of its own, so that the cancellation stays in it.
        try await Task {
            let (result, error) = try await run {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
            #expect(error is CancellationError)
            observed.append(result.attached.values)
        }.value
        #expect(observed.values == [Self.both])
    }

    @Test func aPassingTestReadsNothing() async throws {
        let (observed, error) = try await run {}
        #expect(error == nil)
        #expect(observed.read.values.isEmpty)
        #expect(observed.attached.values.isEmpty)
    }

    @Test func aKnownIssueReadsNothing() async throws {
        let (observed, error) = try await run {
            withKnownIssue { Issue.record("known") }
        }
        #expect(error == nil)
        #expect(observed.read.values.isEmpty)
        #expect(observed.attached.values.isEmpty)
    }

    @Test(arguments: [false, true])
    func aCollectorThatFailsSaysWhyAndChangesNothing(throwing: Bool) async throws {
        let (observed, error) = try await run(failingCollector: true) {
            if throwing { throw Failure() }
            Issue.record("recorded by the body")
        }
        #expect((error as? Failure != nil) == throwing)
        #expect(observed.issues.values == (throwing ? [] : ["recorded by the body"]))
        #expect(observed.attached.values == ["first: not read: Failure()", "second: content of second"])
    }

    @Test func theStandardEvidenceIsToxiproxyAndALogForEachService() {
        let trait: ServerEvidenceTrait = .serverEvidence("sshd-main", "sftpgo")
        #expect(trait.names == ["toxiproxy.json", "sshd-main.log", "sftpgo.log"])
    }

    private static let order = Recorder<String>()

    /// What the tests of `Nesting` record or throw on purpose.
    private struct OnPurpose: Error {}

    /// The traits in the order of `Fault_SSH_Harness`, so Swift Testing itself nests them. The filter drops what the
    /// tests fail with on purpose, and nothing else: the clean-up throws unless the evidence was read before it.
    @Suite(
        .serialized,
        .filterIssues { !($0.error is Unit_VFS_ServerEvidence.OnPurpose || $0.comments == ["on purpose"]) },
        FaultResetTrait(
            cleanups: [
                {
                    guard Unit_VFS_ServerEvidence.order.values.last == "evidence" else { throw Failure() }
                    Unit_VFS_ServerEvidence.order.append("clean-up")
                }
            ], overlap: FaultResetTrait.Overlap()),
        ServerEvidenceTrait(
            collectors: [
                (
                    "fake",
                    {
                        Unit_VFS_ServerEvidence.order.append("evidence")
                        return Data()
                    }
                )
            ], attach: { _, _ in }))
    struct Nesting {
        @Test func theEvidenceOfARecordedIssueIsReadBeforeTheFaultsAreRemoved() {
            Issue.record("on purpose")
        }

        @Test func theEvidenceOfAThrownErrorIsReadBeforeTheFaultsAreRemoved() throws {
            throw OnPurpose()
        }
    }
}
