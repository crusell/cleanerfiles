import InMemoryFS
import TestSupport
import Testing
import VFS

@Suite(.timeLimit(.minutes(1)))
struct Unit_VFS_ListingFileSystem {
    /// Otherwise the time limit of a test could not end it.
    @Test func aCancelledWaitEnds() async throws {
        let files = ListingFileSystem(InMemoryFileSystem())
        let waits = [Task { await files.waitUntilAsked(forBatch: 1) }, Task { await files.waitUntilCancelled() }]
        try await Task.sleep(for: .milliseconds(50))
        for wait in waits { wait.cancel() }
        // One that is cancelled before it begins.
        let late = Task {
            while !Task.isCancelled { await Task.yield() }
            await files.waitUntilAsked(forBatch: 1)
        }
        late.cancel()
        try await withDeadline(.seconds(10)) { for wait in waits + [late] { await wait.value } }
        // None of them is woken once more.
        let reader = Task { for try await _ in files.list(.root) {} }
        try await withDeadline(.seconds(10)) { await files.waitUntilAsked(forBatch: 1) }
        reader.cancel()
        try await withDeadline(.seconds(10)) { await files.waitUntilCancelled() }
        _ = await reader.result
    }
}
