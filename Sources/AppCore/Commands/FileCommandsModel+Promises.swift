import EngineProtocol
import Foundation
import LocalFS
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
        // A job does not go through links, and the other app can have named its folder by one.
        let directory = Location(fileSystem: .local, path: await Self.withoutLinks(folder))
        // Called once: either the engine has not taken the job, or its end is told.
        let job: Job? = await withCheckedContinuation { continuation in
            let submitted = submit(
                .copy(sources: [SourceRef(location: item, newName: name)], destinationDirectory: directory),
                // The setting is for the folders of this app. Here the other app has chosen the place.
                .ask, origin: .dragAndDrop, for: .copy, destinationIsHeld: true,
                onEnd: { continuation.resume(returning: $0) })
            Task { if case .failure = await submitted.value { continuation.resume(returning: nil) } }
        }
        guard let job else { throw CocoaError(.fileWriteUnknown) }
        switch job.state {
        // An item that was skipped is not there, although the job is completed.
        case .completed where job.counters.itemsDone == 0, .cancelled: throw CocoaError(.userCancelled)
        case .completed:
            guard let item = try? await transfers?.topItem(of: job.id) else { throw CocoaError(.fileWriteUnknown) }
            // With Keep Both the old file is still at the URL, and the other app would take that one.
            if item.place?.components.last != name { throw CocoaError(.fileWriteFileExists) }
        default: throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Asks the disk, which can be slow.
    @concurrent private static func withoutLinks(_ folder: VFSPath) async -> VFSPath { resolved(folder) }
}
