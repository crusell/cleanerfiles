import Foundation
import Testing
import VFS

@testable import TestSupport

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ConformanceContext {
    private let fileSystem = InMemoryFileSystem()

    private func subject(
        _ fileSystem: InMemoryFileSystem, connectErrors: ConformanceSubject.ConnectErrors? = nil
    ) -> ConformanceSubject {
        ConformanceSubject(
            name: "small", id: .local, scratch: .root, seed: .root, isRemote: false, connectErrors: connectErrors,
            connect: { fileSystem })
    }

    private func run(
        on fileSystem: InMemoryFileSystem? = nil, runsReadOnly: Bool = false,
        _ body: @escaping @Sendable (ConformanceContext) async throws -> Void
    ) async -> ConformanceOutcome {
        await ConformanceCheck(id: "C99", behaviour: "test", runsReadOnly: runsReadOnly, body: body)
            .run(subject(fileSystem ?? self.fileSystem))
    }

    private func expectFailure(_ outcome: ConformanceOutcome, containing text: String) {
        guard case .failed(let message) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(message.hasPrefix("C99"))
        #expect(message.contains(text))
    }

    @Test func outcomes() async {
        #expect(await run { try $0.require(true, "unused") } == .passed)
        #expect(await run { try $0.skip("nothing here") } == .skipped("nothing here"))
        expectFailure(await run { try $0.require(false, "wrong size") }, containing: "wrong size")
        expectFailure(await run { _ in throw VFSError.timedOut }, containing: "timedOut")
    }

    @Test func verifyRecordsAnIssueThatStartsWithTheID() async {
        let check = ConformanceCheck(id: "C99", behaviour: "test", runsReadOnly: false) {
            try $0.require(false, "broken")
        }
        await withKnownIssue {
            await check.verify(subject(fileSystem))
        } matching: { issue in
            issue.comments.contains { $0.rawValue.hasPrefix("C99") && $0.rawValue.contains("broken") }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func withinDoesNotWaitForAnOperationThatIgnoresCancellation() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (ended, end) = AsyncStream<Void>.makeStream()
        let start = ContinuousClock.now
        let outcome = await run { context in
            try await context.within(.milliseconds(50), "a stuck call") {
                // An unstructured task does not see the cancellation, so this waits for the release.
                await Task { for await _ in gate {} }.value
                end.finish()
            }
        }
        expectFailure(outcome, containing: "a stuck call")
        #expect(start.duration(to: .now) < .seconds(10))
        release.finish()
        for await _ in ended {}
    }

    @Test func withinReturnsTheResultOrTheError() async {
        let outcome = await run { context in
            try context.require(try await context.within(.seconds(10), "quick") { 7 } == 7, "wrong value")
        }
        #expect(outcome == .passed)
        expectFailure(
            await run { try await $0.within(.seconds(10), "quick") { throw VFSError.quotaExceeded } },
            containing: "quotaExceeded")
    }

    @Test func expectNeedsTheRightError() async {
        #expect(await run { try await $0.expect("x", \.isNotFound) { throw VFSError.notFound(.root) } } == .passed)
        expectFailure(await run { try await $0.expect("x", \.isNotFound) {} }, containing: "succeeded")
        expectFailure(
            await run { try await $0.expect("x", \.isNotFound) { throw VFSError.readOnly } }, containing: "readOnly")
        expectFailure(
            await run { try await $0.expect("x", { _ in true }) { throw CancellationError() } },
            containing: "CancellationError")
        // Even when the matcher would take it.
        expectFailure(
            await run {
                try await $0.expect("x", { _ in true }) { throw VFSError.other(domain: "d", code: 1, message: "m") }
            }, containing: "other")
    }

    @Test func expectUnsupported() async {
        #expect(
            await run { try await $0.expectUnsupported("x") { throw VFSError.unsupported(operation: "o") } }
                == .passed)
        expectFailure(await run { try await $0.expectUnsupported("x") {} }, containing: "succeeded")
    }

    @Test func directoryIsRemovedAfterACheckThatThrows() async throws {
        let (made, report) = AsyncStream<VFSPath>.makeStream()
        let outcome = await run { context in
            for _ in 0..<2 {
                let directory = try await context.directory()
                report.yield(directory)
                try await context.fileSystem.writeFile(directory.appending("file"), Data("x".utf8))
            }
            try context.require(false, "after the write")
        }
        report.finish()
        expectFailure(outcome, containing: "after the write")
        var directories: Set<VFSPath> = []
        for await directory in made {
            directories.insert(directory)
            await #expect(throws: VFSError.notFound(directory)) {
                try await fileSystem.stat(directory, followSymlinks: false)
            }
        }
        #expect(directories.count == 2)
    }

    @Test func readOnlySubjectSkipsChecksThatWrite() async {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.readOnly = true
        let readOnly = InMemoryFileSystem(capabilities: capabilities)
        let outcome = await run(on: readOnly) { try $0.require(false, "must not run") }
        guard case .skipped(let reason) = outcome else {
            Issue.record("expected a skip, got \(outcome)")
            return
        }
        #expect(reason.contains("C34"))
        #expect(await run(on: readOnly, runsReadOnly: true) { _ in } == .passed)
    }

    /// The in-memory subjects have nothing to connect to, so C46 would otherwise never run.
    @Test func connectErrorsCheck() async throws {
        let check = try #require(Conformance.checks.first { $0.id == "C46" })
        let refused: @Sendable () async throws -> Void = { throw VFSError.connectionRefused }
        let right = ConformanceSubject.ConnectErrors(
            unresolvableHost: { throw VFSError.hostNotFound("no.invalid") }, closedPort: refused)
        #expect(await check.run(subject(fileSystem, connectErrors: right)) == .passed)
        let wrong = ConformanceSubject.ConnectErrors(unresolvableHost: refused, closedPort: refused)
        guard case .failed(let message) = await check.run(subject(fileSystem, connectErrors: wrong)) else {
            Issue.record("the wrong error passed")
            return
        }
        #expect(message.hasPrefix("C46"))
    }
}
