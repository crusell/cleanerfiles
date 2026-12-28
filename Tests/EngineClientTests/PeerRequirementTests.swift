import Foundation
import TestSupport
import Testing

/// The engine and its clients accept only peers of the same team (docs/security.md section 13.1). The bundle is copied,
/// because the probe finds the service only from its place in `Contents/MacOS` of a bundle.
@Suite(
    .needsDebugBundle,
    .disabled(if: DebugBundle.isSignedAdHoc, "an ad hoc bundle is built without the peer requirement; needs a team"),
    .timeLimit(.minutes(3)))
struct XPC_Engine_PeerRequirement {
    @Test func aProbeOfAnotherSignerIsRefused() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-peer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appending(path: "CleanerFiles.app")
        try FileManager.default.copyItem(at: #require(DebugBundle.url), to: copy)

        // `unchecked-hello` has no requirement of its own, so only the engine can refuse it.
        let scenarios = ["hello", "unchecked-hello"]
        for scenario in scenarios {
            let run = try await ProbeRun.run([scenario], in: copy)
            #expect(run.status == 0, "\(scenario) \(run.lines)")
            #expect(run.lines.map(\.kind) == ["hello"], "\(scenario) \(run.lines)")
        }

        try signAdHoc(copy.appending(path: "Contents/MacOS/EngineProbe"))
        for scenario in scenarios {
            let run = try await ProbeRun.run([scenario], in: copy)
            #expect(run.status == 1, "\(scenario) \(run.lines)")
            #expect(run.lines.map(\.kind) == ["error"], "\(scenario) \(run.lines)")
        }
        #expect(try await engines(of: copy, goneWithin: .seconds(5)), "An engine was left by a refused probe")
    }

    private func signAdHoc(_ executable: URL) throws {
        let codesign = try Process.run(
            URL(filePath: "/usr/bin/codesign"), arguments: ["--force", "--sign", "-", executable.path])
        codesign.waitUntilExit()
        try #require(codesign.terminationStatus == 0)
    }

    /// False if an engine of this bundle is still there after `limit`; it is then killed.
    private func engines(of bundle: URL, goneWithin limit: Duration) async throws -> Bool {
        let engine = bundle.appending(path: "Contents/XPCServices/CleanerFilesEngine.xpc/Contents/MacOS")
            .appending(path: "CleanerFilesEngine")
        let path = try #require(
            realpath(engine.path, nil).map { path in
                defer { free(path) }
                return String(cString: path)
            })
        let end = ContinuousClock.now + limit
        while !processes(at: path).isEmpty {
            guard ContinuousClock.now < end else {
                for process in processes(at: path) { kill(process, SIGKILL) }
                return false
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    /// By the full path of the executable: an engine with the same name may belong to someone else.
    private func processes(at path: String) -> [pid_t] {
        var ids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 100)
        let count = proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.size))
        return ids.prefix(Int(count)).filter { id in
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { buffer in
                proc_pidpath(id, buffer.baseAddress, UInt32(buffer.count)) > 0
                    && String(cString: buffer.baseAddress!) == path
            }
        }
    }
}
