import Foundation
import TestSupport
import Testing

/// The real engine, started by launchd from the debug bundle, answers through `EngineClient`.
@Suite(.needsDebugBundle, .timeLimit(.minutes(2)))
struct XPC_Engine_Service {
    @Test func helloComesFromAnotherProcess() async throws {
        // `XPC_Engine_Lifetime` shows that this process lives; here launchd kills it as soon as the probe quits.
        let run = try await ProbeRun.run(["hello"], in: #require(DebugBundle.url))
        #expect(run.status == 0)
        #expect(run.lines.map(\.kind) == ["hello"])
        let engine = try #require(run.lines.first?.processID)
        #expect(engine != run.processID)
        #expect(engine != getpid())
    }

    @Test func aListingArrivesInBatches() async throws {
        let run = try await ProbeRun.run(["list", "--files", "2500"], in: #require(DebugBundle.url))
        #expect(run.status == 0)
        #expect(
            run.lines == [
                .init(kind: "stat", name: "file-000000"),
                .init(kind: "batch", entries: 1_000, first: "file-000000"),
                .init(kind: "batch", entries: 1_000, first: "file-001000"),
                .init(kind: "batch", entries: 500, first: "file-002000"),
                .init(kind: "list", batchCount: 3),
            ])
    }

    @Test func aLocalFolderIsListed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["one.txt", "two.txt", "tre är å.txt"]
        for name in names { try Data(name.utf8).write(to: folder.appending(path: name)) }

        let run = try await ProbeRun.run(["local", "--path", folder.path], in: #require(DebugBundle.url))
        #expect(run.status == 0)
        #expect(run.lines("stat") == [.init(kind: "stat", name: folder.lastPathComponent)])
        #expect(run.lines("batch").map(\.entries) == [names.count])
        #expect(names.contains(run.lines("batch").first?.first ?? ""))
        #expect(run.lines("list") == [.init(kind: "list", batchCount: 1)])
    }

    /// Without launchd there is no service to listen for. An error that left `main.swift` would be a trap (status 5).
    @Test func anEngineThatCannotListenEndsWithoutACrash() throws {
        let engine = "Contents/XPCServices/CleanerFilesEngine.xpc/Contents/MacOS/CleanerFilesEngine"
        let process = try Process.run(#require(DebugBundle.url).appending(path: engine), arguments: [])
        process.waitUntilExit()
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 1)
    }
}
