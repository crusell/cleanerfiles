import Foundation
import TestSupport
import Testing

/// The sync plan through the real engine (docs/transfers.md section 18.3).
@Suite(.needsDebugBundle, .timeLimit(.minutes(3)))
struct XPC_Engine_SyncPlan {
    /// The probe compares 2,000 files with an empty folder, reads every page, discards the plan and asks once more.
    @Test func aPlanOfTwoThousandEntriesComesInFourPagesAndIsFreed() async throws {
        let run = try await ProbeRun.run(["sync-plan"], in: #require(DebugBundle.url), deadline: .seconds(150))
        #expect(run.status == 0, "\(run.lines)")

        #expect(!run.lines("progress").isEmpty)
        let plan = try #require(run.lines("plan").first)
        #expect(plan.copy == 2_000)
        #expect(plan.update == 0 && plan.delete == 0 && plan.conflict == 0 && plan.identical == 0 && plan.errors == 0)
        let pages = run.lines("page")
        #expect(pages.map(\.entries) == [500, 500, 500, 500])
        #expect(pages.map(\.hasMore) == [true, true, true, false])
        // The probe fails unless each index from 0 on is there once.
        #expect(run.lines("indexes").map(\.entries) == [2_000])
        let gone = try #require(run.lines("gone").first, "A page of a discarded plan was no error")
        #expect(gone.domain == "EngineService")
        #expect(gone.code == 3)
    }
}
