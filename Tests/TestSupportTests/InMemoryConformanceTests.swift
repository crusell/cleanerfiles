import Testing

@testable import TestSupport

@Suite(.tags(.unit, .vfs), .serialized)
struct Unit_VFS_InMemoryConformance {
    @Test(arguments: InMemorySubjects.all, Conformance.readChecks)
    func read(_ subject: ConformanceSubject, _ check: ConformanceCheck) async throws {
        try await verify(subject, check)
    }

    @Test(arguments: InMemorySubjects.all, Conformance.writeChecks)
    func write(_ subject: ConformanceSubject, _ check: ConformanceCheck) async throws {
        try await verify(subject, check)
    }

    @Test(arguments: InMemorySubjects.all, Conformance.namespaceChecks)
    func namespace(_ subject: ConformanceSubject, _ check: ConformanceCheck) async throws {
        try await verify(subject, check)
    }

    /// Also fails when a check skips although it has something to check, or the other way round.
    private func verify(_ subject: ConformanceSubject, _ check: ConformanceCheck) async throws {
        let expectedSkips = try #require(InMemorySubjects.expectedSkips[subject.name])
        let outcome = await check.verify(subject)
        let skipped = if case .skipped = outcome { true } else { false }
        #expect(skipped == expectedSkips.contains(check.id), "\(check.id) on \(subject.name): \(outcome)")
    }
}
