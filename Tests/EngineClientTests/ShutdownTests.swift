import Foundation
import TestSupport
import Testing

/// The app quits during a transfer and starts again, with the setting that interrupted transfers wait for the user
/// (docs/transfers.md section 16).
@Suite(.needsDebugBundle, .timeLimit(.minutes(10)))
struct XPC_Engine_Shutdown {
    /// Enough that the job still runs when 100 of them are copied.
    private static let files = 20_000

    @Test func aJobIsPausedByPrepareShutdownAndGoesOnAfterResume() async throws {
        try await TransferTrees.withFolder { folder in
            let source = folder.appending(path: "source")
            let destination = folder.appending(path: "destination")
            let bytes = try await onDedicatedThread {
                try TransferTrees.makeFolder(source.path)
                try TransferTrees.makeFolder(destination.path)
                return try TransferTrees.makeSmallFiles(Self.files, seed: 3, in: source)
            }
            let run = try await TransferGate.shared.run(
                ["shutdown", "--source", source.path, "--destination", destination.path],
                in: #require(DebugBundle.url), deadline: .seconds(180))
            try #require(run.status == 0, "\(run.lines)")

            let shutdown = try #require(run.lines("shutdown").first)
            let milliseconds = try #require(shutdown.milliseconds)
            print("XPC_Engine_Shutdown: prepareShutdown took \(milliseconds) ms")
            #expect(milliseconds < 1_000)
            #expect(shutdown.hasEndedInOrder == true, "The journal was not flushed and marked before the reply")

            let restored = try #require(run.lines("restored").first)
            #expect(restored.processID != shutdown.processID)
            #expect(restored.state == "paused")
            #expect(restored.pauseReason == "restoredPaused")
            #expect(try #require(restored.itemsDone) >= 100, "The journal has lost items that were done")

            let finished = try #require(run.lines("finished").first)
            #expect(finished.state == "completed")
            #expect(finished.bytesDone == bytes)
            let copy = destination.appending(path: "source")
            #expect(try await onDedicatedThread { try TransferTrees.differences(source, copy) } == [])
        }
    }
}
