import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_FaultTier {
    private struct Failure: Error, Equatable {
        let step: String
    }

    private func endpoints(fault: String?, runtime: String?) -> TestEndpoints {
        var environment: [String: String] = [:]
        environment["CFM_TEST_FAULT"] = fault
        environment["CFM_TEST_RUNTIME"] = runtime
        return TestEndpoints(environment: environment, envFile: URL(filePath: "/nonexistent/.env.generated"))
    }

    @Test(
        arguments: [
            (nil, "compose", false), ("0", "compose", false), ("1", "native", false), ("1", nil, false),
            ("1", "compose", true),
        ] as [(String?, String?, Bool)])
    func runsOnlyWithTheVariableAndTheComposeStack(fault: String?, runtime: String?, runs: Bool) async throws {
        let trait: ConditionTrait = .faultTier(endpoints: endpoints(fault: fault, runtime: runtime))
        #expect(try await trait.evaluate() == runs)
        #expect(trait.comments.map(\.rawValue) == ["the fault tier needs CFM_TEST_FAULT=1 and the compose servers"])
    }

    /// A trait with an overlap state of its own, whose clean-ups note their names and throw where `failing` says so.
    private func trait(
        _ ran: Recorder<String>, failing: Set<String> = [], overlap: FaultResetTrait.Overlap = .init()
    ) -> FaultResetTrait {
        let cleanups = ["first", "second"].map { name -> @Sendable () async throws -> Void in
            {
                try Task.checkCancellation()
                ran.append(name)
                if failing.contains(name) { throw Failure(step: name) }
            }
        }
        return FaultResetTrait(cleanups: cleanups, overlap: overlap)
    }

    private func scope(
        _ trait: FaultResetTrait, _ body: @Sendable () async throws -> Void = {}
    ) async throws {
        try await trait.provideScope(for: #require(Test.current), testCase: Test.Case.current, performing: body)
    }

    @Test func runsTheCleanUpsAfterTheTestInOrder() async throws {
        let ran = Recorder<String>()
        let trait = trait(ran)
        #expect(trait.isRecursive)
        try await scope(trait) { ran.append("body") }
        try await scope(trait) { ran.append("body") }
        #expect(ran.values == ["body", "first", "second", "body", "first", "second"])
    }

    @Test func aFailingTestStillRunsTheCleanUps() async throws {
        let ran = Recorder<String>()
        let trait = trait(ran, failing: ["first"])
        await #expect(throws: Failure(step: "body")) {
            try await scope(trait) { throw Failure(step: "body") }
        }
        #expect(ran.values == ["first", "second"])
    }

    @Test func aCancelledTestStillRunsTheCleanUps() async throws {
        let ran = Recorder<String>()
        let trait = trait(ran)
        let test = try #require(Test.current)
        let task = Task {
            try await trait.provideScope(for: test, testCase: nil) {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ran.values == ["first", "second"])
    }

    @Test(arguments: [["first"], ["first", "second"]])
    func everyCleanUpRunsAndTheFirstErrorIsThrown(failing: Set<String>) async throws {
        let ran = Recorder<String>()
        let trait = trait(ran, failing: failing)
        await #expect(throws: Failure(step: "first")) { try await scope(trait) }
        #expect(ran.values == ["first", "second"])
    }

    @Test func aSecondTestInTheScopeThrows() async throws {
        let ran = Recorder<String>()
        let overlap = FaultResetTrait.Overlap()
        let outer = trait(ran, failing: ["first"], overlap: overlap)
        let inner = trait(ran, overlap: overlap)
        await #expect(throws: Failure(step: "first")) {
            try await scope(outer) {
                let error = await #expect(throws: (any Error).self) {
                    try await scope(inner) { ran.append("inner body") }
                }
                #expect(error.map { "\($0)" }?.contains("--no-parallel") == true)
                // The refused test cleaned nothing up under the running one.
                #expect(ran.values.isEmpty)
            }
        }
        // Free again, although a clean-up threw.
        try await scope(inner) { ran.append("body") }
        #expect(ran.values == ["first", "second", "body", "first", "second"])
    }

    @Test func theTimeOutsAreThoseOfTheTestPlan() {
        #expect(FaultTimeouts.connect == .seconds(3))
        #expect(FaultTimeouts.reply == .seconds(2))
        #expect(FaultTimeouts.dataStall == .seconds(2))
        #expect(FaultTimeouts.keepAliveInterval == .seconds(1))
        #expect(FaultTimeouts.backOffStep == .milliseconds(100))
    }
}
