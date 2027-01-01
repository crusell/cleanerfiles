import EngineProtocol
import Foundation
import VFS

/// Items on servers that are dragged out of the app (ui.md section 4.2).
extension FileCommandsModel {
    /// Brings `item` to this URL, which the other app has asked for, with one copy job, and returns when that has ended.
    /// Throws when the item has not arrived, without the text of a server. What a failed job leaves is the engine's, as
    /// for any other copy.
    package func fulfilPromise(of item: Location, at url: URL) async throws(CocoaError) {
        guard let path = VFSPath(url), let name = path.components.last, let folder = path.parent else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        // Called once: either the engine has not taken the job, or its end is told.
        let job: Job? = await withCheckedContinuation { continuation in
            let submitted = submit(
                .copy(
                    sources: [SourceRef(location: item, newName: name)],
                    destinationDirectory: Location(fileSystem: .local, path: folder)),
                origin: .dragAndDrop, for: .copy, destinationIsHeld: true,
                onEnd: { continuation.resume(returning: $0) })
            Task { if case .failure = await submitted.value { continuation.resume(returning: nil) } }
        }
        switch job?.state {
        // An item that was skipped is not there, although the job is completed.
        case .completed where job?.counters.itemsDone == 0: throw CocoaError(.userCancelled)
        case .completed: return
        case .cancelled: throw CocoaError(.userCancelled)
        default: throw CocoaError(.fileWriteUnknown)
        }
    }
}
