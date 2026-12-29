import Foundation
import Testing

/// What `scripts/test-fault` reruns and how it ends. A stand-in `swift` replays output recorded with Swift 6.4, so no
/// test builds a package or needs a server.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_TestFaultScript {
    /// One call of the stand-in: what it prints, the xUnit report it writes, if any, and its exit code.
    private struct Call: Sendable {
        var output: String
        var report: String?
        var status: Int32
    }

    private struct Run {
        var status: Int32
        var output: String
        /// For each call of `swift`: `CFM_TEST_FAULT` and the arguments.
        var calls: [String]
    }

    /// Call n replays n.out, n.xml and n.status, and adds its arguments to the file `calls`.
    private static let standIn = """
        #!/bin/sh
        cd "$(dirname "$0")"
        echo "$CFM_TEST_FAULT $*" >> calls
        n=$(($(wc -l < calls)))
        cat "$n.out"
        while [ $# -gt 0 ]; do
            if [ "$1" = --xunit-output ] && [ -f "$n.xml" ]; then cp "$n.xml" "${2%.xml}-swift-testing.xml"; fi
            shift
        done
        exit "$(cat "$n.status")"

        """

    /// Runs a copy of the script, which takes the folder above its own as the package root.
    private func run(_ recorded: [Call], arguments: [String] = []) throws -> Run {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("test-fault-\(UUID().uuidString)")
        let scripts = root.appendingPathComponent("scripts")
        let bin = root.appendingPathComponent("bin")
        try files.createDirectory(at: scripts, withIntermediateDirectories: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let script = scripts.appendingPathComponent("test-fault")
        try files.copyItem(
            at: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("scripts/test-fault"),
            to: script)
        let swift = bin.appendingPathComponent("swift")
        try Self.standIn.write(to: swift, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)
        for (index, call) in recorded.enumerated() {
            let base = bin.appendingPathComponent("\(index + 1)")
            try call.output.write(to: base.appendingPathExtension("out"), atomically: true, encoding: .utf8)
            try call.report?.write(to: base.appendingPathExtension("xml"), atomically: true, encoding: .utf8)
            try "\(call.status)".write(to: base.appendingPathExtension("status"), atomically: true, encoding: .utf8)
        }

        let process = Process()
        let pipe = Pipe()
        process.executableURL = script
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = bin.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment["CFM_TEST_FAULT"] = nil
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let calls = (try? String(contentsOf: bin.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
        return Run(
            status: process.terminationStatus, output: String(decoding: output, as: UTF8.self),
            calls: calls.split(separator: "\n").map(String.init))
    }

    private static func report(_ testCases: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuites>
            <testsuite name="TestResults" errors="0">
        \(testCases)
            </testsuite>
        </testsuites>
        """
    }

    private static let passingRun = Call(
        output: """
            ◇ Test run started.
            ━ Test known() recorded a known issue at Samples.swift:23:38: Issue recorded
            ━ Test known() passed after 0.001 seconds with 1 known issue.
            ━ Test run with 2 tests in 1 suite passed after 0.001 seconds with 1 known issue.
            ◇ Test run started.
            ✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.

            """,
        report: report(
            """
                    <testcase classname="AlphaTests.Fault_Sample_Alpha" name="known()" time="5.6666e-05"/>
                    <testcase classname="AlphaTests.Fault_Sample_Alpha" name="skipped()" time="0.0">
                        <skipped/>
                    </testcase>
            """),
        status: 0)

    /// Four tests fail: two of `Fault_Sample_Alpha`, one in a suite nested in it, and a free function. Suite
    /// `Fault_Sample_Beta` has a `sameName()` too, which passes. A display name shows only in the output.
    private static let failingRun = Call(
        output: """
            ◇ Test run started.
            ✔ Test sameName() passed after 0.001 seconds.
            ✔ Test run with 1 test in 1 suite passed after 0.001 seconds.
            ◇ Test run started.
            ✘ Test sameName() failed after 0.001 seconds with 1 issue.
            ✘ Test "a display name [x].*" failed after 0.001 seconds with 1 issue.
            ✘ Test inside() failed after 0.001 seconds with 1 issue.
            ✘ Test Fault_Sample_Free() failed after 0.001 seconds with 1 issue.
            ━ Test known() passed after 0.001 seconds with 1 known issue.
            ✘ Test run with 5 tests in 2 suites failed after 0.002 seconds with 5 issues (including 1 known issue).

            """,
        report: report(
            """
                    <testcase classname="BetaTests.Fault_Sample_Beta" name="sameName()" time="7.5709e-05"/>
                    <testcase classname="AlphaTests.Fault_Sample_Alpha" name="known()" time="5.6666e-05"/>
                    <testcase classname="AlphaTests.Fault_Sample_Alpha" name="sameName()" time="0.000151084">
                        <failure message="Expectation failed: first line
            &lt;testcase classname=&quot;x&quot; name=&quot;y&quot;/&gt; (error)"/>
                    </testcase>
                    <testcase classname="AlphaTests.Fault_Sample_Alpha" name="parameterised(value:)" time="0.000511667">
                        <failure message="Expectation failed: value != 2 (error)"/>
                        <failure message="Expectation failed: value != 3 (error)"/>
                    </testcase>
                    <testcase classname="AlphaTests.Fault_Sample_Alpha.Nested" name="inside()" time="0.000121208">
                        <failure message="Expectation failed: false (error)"/>
                    </testcase>
                    <testcase classname="AlphaTests" name="Fault_Sample_Free()" time="0.000110834">
                        <failure message="Expectation failed: false (error)"/>
                    </testcase>
            """),
        status: 1)

    private static let failed = [
        "AlphaTests.Fault_Sample_Alpha/sameName()",
        "AlphaTests.Fault_Sample_Alpha/parameterised(value:)",
        "AlphaTests.Fault_Sample_Alpha.Nested/inside()",
        "AlphaTests/Fault_Sample_Free()",
    ]

    /// The rerun of `failingRun`, in which `inside()` fails again if `insideFails`.
    private static func rerun(insideFails: Bool) -> Call {
        let failure = insideFails ? "<failure message=\"Expectation failed: false (error)\"/>" : ""
        return Call(
            output: """
                ◇ Test run started.
                \(insideFails ? "✘" : "✔") Test run with 4 tests in 2 suites \(insideFails ? "failed" : "passed") after 0.001 seconds.

                """,
            report: report(
                """
                        <testcase classname="AlphaTests.Fault_Sample_Alpha" name="sameName()" time="0.0001"/>
                        <testcase classname="AlphaTests.Fault_Sample_Alpha" name="parameterised(value:)" time="0.0001"/>
                        <testcase classname="AlphaTests.Fault_Sample_Alpha.Nested" name="inside()" time="0.0001">
                            \(failure)
                        </testcase>
                        <testcase classname="AlphaTests" name="Fault_Sample_Free()" time="0.0001"/>
                """),
            status: insideFails ? 1 : 0)
    }

    @Test func aPassingRunIsNotRepeated() throws {
        let result = try run([Self.passingRun])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.count == 1)
        let call = try #require(result.calls.first)
        #expect(call.hasPrefix("1 test --no-parallel "), "\(call)")
        #expect(call.hasSuffix(" --filter Fault_"), "\(call)")
        #expect(result.output.contains("Test run with 2 tests"))
        #expect(!result.output.contains("flaky"))
    }

    @Test func aTestThatPassesTheSecondTimeIsFlaky() throws {
        let result = try run([Self.failingRun, Self.rerun(insideFails: false)])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.calls.count == 2)
        let call = try #require(result.calls.last)
        #expect(call.hasPrefix("1 test --no-parallel "), "\(call)")
        #expect(call.contains(" --skip-build "), "\(call)")
        // Anchored and escaped, so that only the failed tests run again, and each parameterised one as a whole.
        for filter in [
            #"^AlphaTests[./]Fault_Sample_Alpha[./]sameName\(\)(/|$)"#,
            #"^AlphaTests[./]Fault_Sample_Alpha[./]parameterised\(value:\)(/|$)"#,
            #"^AlphaTests[./]Fault_Sample_Alpha[./]Nested[./]inside\(\)(/|$)"#,
            #"^AlphaTests[./]Fault_Sample_Free\(\)(/|$)"#,
        ] {
            #expect(call.contains("--filter \(filter)"), "\(call)")
        }
        #expect(call.components(separatedBy: "--filter").count == 5, "\(call)")
        for test in Self.failed {
            #expect(result.output.contains("\nflaky: \(test)\n"), "\(result.output)")
        }
        #expect(!result.output.contains("\nfailed: "))
    }

    @Test func aTestThatFailsTwiceFailsTheRun() throws {
        let result = try run([Self.failingRun, Self.rerun(insideFails: true)])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.calls.count == 2)
        #expect(result.output.contains("\nfailed: AlphaTests.Fault_Sample_Alpha.Nested/inside()\n"), "\(result.output)")
        #expect(result.output.contains("\nflaky: AlphaTests.Fault_Sample_Alpha/sameName()\n"), "\(result.output)")
        #expect(!result.output.contains("flaky: AlphaTests.Fault_Sample_Alpha.Nested"), "\(result.output)")
    }

    @Test func aRerunThatRanNoTestFailsTheRun() throws {
        let nothing = Call(output: "warning: No matching test cases were run\n", report: Self.report(""), status: 0)
        let result = try run([Self.failingRun, nothing])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.output.contains("\nnot rerun: AlphaTests.Fault_Sample_Alpha/sameName()\n"), "\(result.output)")
        #expect(!result.output.contains("flaky:"))
    }

    /// Runs in which not every failure has the name of a test, so that a rerun could hide one.
    private static let untrusted: [(name: String, call: Call)] = [
        (
            "build error",
            Call(output: "Samples.swift:1:1: error: cannot find 'x' in scope\nerror: fatalError\n", status: 1)
        ),
        // Swift Testing writes no report for a crash, and SwiftPM then writes none for any target.
        (
            "crash",
            Call(
                output: """
                    ◇ Test run started.
                    BetaTests/Extra.swift:17: Fatal error: sample crash
                    ◇ Test run started.
                    ✘ Test run with 10 tests in 3 suites failed after 0.008 seconds with 10 issues.

                    """,
                status: 1)
        ),
        // The suite is in the same test target as the named failures, so only its line shows it.
        (
            "issue of a suite",
            Call(
                output: "✘ Suite Fault_Sample_Extra recorded an issue at Extra.swift:15:2: Caught error: Broken()\n"
                    + failingRun.output,
                report: failingRun.report, status: 1)
        ),
        (
            "failed run without a failed test",
            Call(
                output: failingRun.output + """
                    ◇ Test run started.
                    ✘ Test run with 2 tests in 1 suite failed after 0.001 seconds with 1 issue.

                    """,
                report: failingRun.report, status: 1)
        ),
        ("cut off with exit code 0", Call(output: "◇ Test run started.\n◇ Test plain() started.\n", status: 0)),
        ("no test run", Call(output: "warning: No matching test cases were run\n", status: 0)),
        // As without the servers: Swift Testing calls this a passed run.
        (
            "every test skipped",
            Call(
                output: """
                    ◇ Test run started.
                    ➜ Suite Fault_Sample_Alpha skipped: "server sshMain not running"
                    ✔ Test run with 1 test in 1 suite passed after 0.001 seconds.

                    """,
                report: report(
                    """
                            <testcase classname="AlphaTests.Fault_Sample_Alpha" name="sameName()" time="0.0">
                                <skipped/>
                            </testcase>
                    """),
                status: 0)
        ),
    ]

    @Test(arguments: [
        "build error", "crash", "issue of a suite", "failed run without a failed test", "cut off with exit code 0",
        "no test run", "every test skipped",
    ])
    func aRunThatCannotBeTrustedFailsWithoutARerun(name: String) throws {
        let call = try #require(Self.untrusted.first { $0.name == name }?.call)
        // A second recording that passes, so that a rerun would turn the run green.
        let result = try run([call, Self.rerun(insideFails: false)])
        #expect(result.status == 1, "\(result.output)")
        #expect(result.calls.count == 1, "\(result.output)")
        #expect(result.output.contains("test-fault: "), "\(result.output)")
    }

    @Test func anArgumentPrintsTheUsage() throws {
        let result = try run([], arguments: ["Fault_FTP_"])
        #expect(result.status == 2, "\(result.output)")
        #expect(result.output.contains("usage: scripts/test-fault"), "\(result.output)")
        #expect(result.calls.isEmpty)
    }
}
