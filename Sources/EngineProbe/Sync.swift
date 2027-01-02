#if DEBUG
    import EngineClient
    import EngineProtocol
    import Foundation
    import VFS

    /// The scenario of a sync plan (docs/transfers.md section 18.3).
    enum Sync {
        /// Compares 2,000 files with an empty folder, reads the plan page by page, discards it and asks for a page once
        /// more. Throws unless the pages hold each index from 0 on once.
        static func plan(_ hello: Hello) async throws {
            let full = DebugConnection.spec(fileCount: 2_000)
            let empty = DebugConnection.spec(fileCount: 0)
            let client = Scenarios.client(hello)
            defer { client.close() }
            for spec in [full, empty] { _ = try await client.send(.connect(spec, certificatePin: nil)) }
            // One way, from left to right.
            let spec = SyncSpec(
                left: Location(fileSystem: .connection(full.id), path: .root),
                right: Location(fileSystem: .connection(empty.id), path: .root))

            var result: SyncPlan?
            for try await update in client.syncCompare(spec) {
                switch update {
                case .progress(let progress):
                    try Reporter.line("progress", ["items": progress.itemsCompared])
                case .plan(let plan):
                    result = plan
                    let counts = plan.counts
                    try Reporter.line(
                        "plan",
                        [
                            "copy": counts.copy, "update": counts.update, "delete": counts.delete,
                            "conflict": counts.conflict, "identical": counts.identical, "errors": counts.error,
                        ])
                }
            }
            guard let plan = result else { throw ProbeFailure(description: "The comparison ended without a plan.") }

            var indexes: [Int] = []
            var number = 0
            var hasMore = true
            while hasMore {
                let page = try await client.syncPlanPage(plan.id, page: number)
                try Reporter.line("page", ["entries": page.entries.count, "hasMore": page.hasMore])
                guard !page.entries.isEmpty || !page.hasMore else {
                    throw ProbeFailure(description: "Page \(number) is empty, but more pages follow.")
                }
                indexes += page.entries.map(\.index)
                hasMore = page.hasMore
                number += 1
            }
            guard indexes.sorted() == Array(indexes.indices) else {
                throw ProbeFailure(description: "The pages do not hold each index once.")
            }
            try Reporter.line("indexes", ["entries": indexes.count])

            try await client.discardSyncPlan(plan.id)
            do {
                _ = try await client.syncPlanPage(plan.id, page: 0)
                throw ProbeFailure(description: "A discarded plan still has pages.")
            } catch VFSError.other(let domain, let code, _) {
                try Reporter.line("gone", ["domain": domain, "code": code])
            }
        }
    }
#endif
