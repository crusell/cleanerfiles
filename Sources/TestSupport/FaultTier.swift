import Synchronization
import Testing

/// The client time-outs that fault tests inject instead of those of `protocols.md` section 2.4 (`testing.md` section 8.1).
public enum FaultTimeouts {
    public static let connect: Duration = .seconds(3)
    public static let reply: Duration = .seconds(2)
    public static let dataStall: Duration = .seconds(2)
    public static let keepAliveInterval: Duration = .seconds(1)
    public static let backOffStep: Duration = .milliseconds(100)
}

/// After each test, also a failed or cancelled one, removes every fault that the test put on the servers.
public struct FaultResetTrait: TestTrait, SuiteTrait, TestScoping {
    /// The name of the test that is in the scope. Toxics are shared state, so there is at most one.
    package final class Overlap: Sendable {
        package static let shared = Overlap()

        private let running = Mutex<String?>(nil)

        package init() {}

        fileprivate func enter(_ name: String) throws {
            try running.withLock { running in
                if let other = running { throw Overlapping(first: other, second: name) }
                running = name
            }
        }

        fileprivate func leave() {
            running.withLock { $0 = nil }
        }
    }

    private struct Overlapping: Error, CustomStringConvertible {
        let first: String
        let second: String

        var description: String {
            "\(second) started while \(first) ran; faults are shared state, so run the fault tier with --no-parallel"
        }
    }

    /// The compose stack first: toxiproxy is one of its services.
    package static let standardCleanups: [@Sendable () async throws -> Void] = [
        { try await ComposeStack().removeFaults() },
        {
            guard let toxiproxy = Toxiproxy.current else { throw NoToxiproxy() }
            try await toxiproxy.reset()
        },
    ]

    private struct NoToxiproxy: Error, CustomStringConvertible {
        var description: String { "CFM_TEST_TOXIPROXY has no value, so the toxics cannot be removed" }
    }

    private let cleanups: [@Sendable () async throws -> Void]
    private let overlap: Overlap

    package init(
        cleanups: [@Sendable () async throws -> Void] = FaultResetTrait.standardCleanups,
        overlap: Overlap = .shared
    ) {
        self.cleanups = cleanups
        self.overlap = overlap
    }

    /// On a suite, after each of its tests.
    public var isRecursive: Bool { true }

    public func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let cleanups = cleanups
        let overlap = overlap
        try overlap.enter(test.name)
        try await withCleanup {
            try await function()
        } cleanup: {
            defer { overlap.leave() }
            var first: (any Error)?
            for cleanup in cleanups {
                do {
                    try await cleanup()
                } catch {
                    first = first ?? error
                }
            }
            if let first { throw first }
        }
    }
}

extension Trait where Self == FaultResetTrait {
    public static var faultReset: Self { FaultResetTrait() }
}

extension Trait where Self == ConditionTrait {
    /// Skips unless `CFM_TEST_FAULT` is `1` and the runtime is `compose`.
    public static var faultTier: Self { faultTier(endpoints: .current) }

    package static func faultTier(endpoints: TestEndpoints) -> Self {
        .enabled("the fault tier needs CFM_TEST_FAULT=1 and the compose servers") {
            endpoints.environment["CFM_TEST_FAULT"] == "1" && endpoints.value(for: "CFM_TEST_RUNTIME") == "compose"
        }
    }
}
