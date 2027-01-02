import EngineProtocol
import SyncEngine
import TransferEngine
import VFS

/// Tells the cache when an edited file has been uploaded. The item is done only after that, so the app can give the copy up
/// as soon as it hears of the end.
struct CachePerformer: ItemPerformer {
    private let base = SyncPerformer()
    let cache: @Sendable () -> FileCache?

    func perform(_ work: ItemWork) async throws -> ItemDetails {
        let details = try await base.perform(work)
        if case .uploadEditedFile(_, let location, _, _) = work.spec.operation, let sent = details.sourceSnapshot,
            let snapshot = details.resultSnapshot
        {
            // The file is on the server. If this fails, the copy counts as unsent, and the next upload finds the same there.
            try? await cache()?.noteUpload(of: location, sent: sent, snapshot: snapshot)
        }
        return details
    }

    func removeMany(_ items: [TransferItem], on fileSystem: any FileSystem) async throws -> [JobItemID: VFSError] {
        try await base.removeMany(items, on: fileSystem)
    }

    func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await base.discard(item, on: destination)
    }

    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack {
        try await base.takeBack(item, cycle, on: fileSystem)
    }

    func exclusions(of sync: SyncSpec) -> EntryFilter? { base.exclusions(of: sync) }
}
