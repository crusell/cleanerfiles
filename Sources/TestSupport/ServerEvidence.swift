import Foundation
import Synchronization
import Testing

/// Attaches what the servers know to a test that fails (`testing.md` section 17). A test fails here when it records an
/// issue that is not a known one, or when it throws.
///
/// List it after `.faultReset`, so that it is the inner scope and reads before the faults are removed.
public struct ServerEvidenceTrait: TestTrait, SuiteTrait, TestScoping {
    /// The name of the attachment, and what reads its content.
    package typealias Collector = (name: String, read: @Sendable () async throws -> Data)

    private let collectors: [Collector]
    private let attach: @Sendable (_ content: Data, _ name: String) -> Void

    package init(
        collectors: [Collector],
        attach: @escaping @Sendable (_ content: Data, _ name: String) -> Void = {
            Attachment.record([UInt8]($0), named: $1)
        }
    ) {
        self.collectors = collectors
        self.attach = attach
    }

    fileprivate init(services: [String]) {
        let toxiproxy: Collector = (
            "toxiproxy.json",
            {
                guard let toxiproxy = Toxiproxy.current else { throw NoToxiproxy() }
                return try await toxiproxy.state()
            }
        )
        let logs = services.map { service -> Collector in
            ("\(service).log", { Data(try await ComposeStack().logs(service).utf8) })
        }
        self.init(collectors: [toxiproxy] + logs)
    }

    private struct NoToxiproxy: Error, CustomStringConvertible {
        var description: String { "CFM_TEST_TOXIPROXY has no value" }
    }

    package var names: [String] { collectors.map(\.name) }

    /// On a suite, for each of its tests.
    public var isRecursive: Bool { true }

    public func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let failures = Recorder<Void>()
        let watch: IssueHandlingTrait = .compactMapIssues { issue in
            if issue.isFailure { failures.append(()) }
            return issue
        }
        do {
            try await watch.provideScope(for: test, testCase: testCase, performing: function)
        } catch {
            await attachEvidence()
            throw error
        }
        if !failures.values.isEmpty { await attachEvidence() }
    }

    private func attachEvidence() async {
        for (name, read) in collectors {
            // A task of its own, because a test that timed out is cancelled.
            let content = await Task {
                do {
                    return try await read()
                } catch {
                    return Data("not read: \(error)".utf8)
                }
            }.value
            attach(content, name)
        }
    }
}

extension Trait where Self == ServerEvidenceTrait {
    /// The state of toxiproxy, and the last 200 log lines of each of `services` of the compose stack.
    public static func serverEvidence(_ services: String...) -> Self { ServerEvidenceTrait(services: services) }
}
