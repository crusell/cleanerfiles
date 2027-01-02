import ConnectionStore
import Foundation
import Synchronization
import Testing
import VFS

@testable import AppCore

func name(_ text: String) -> FileName {
    FileName(raw: Data(text.utf8))
}

func location(_ components: String..., in fileSystem: FileSystemID = .local) throws -> Location {
    Location(fileSystem: fileSystem, path: try VFSPath(components: components.map(name)))
}

extension ListingRows {
    /// The entries in display order.
    var shown: [Entry] { order.map { entries[Int($0)] } }
    var names: [String] { shown.map(\.name.display) }
}

/// The first update that matches, with the names that it shows.
@discardableResult
@MainActor func shownNames(
    _ changes: AsyncStream<ListingUpdate>, where isMet: (ListingUpdate) -> Bool
) async throws -> [String] {
    var match: ListingUpdate?
    for await update in changes where isMet(update) {
        match = update
        break
    }
    return try #require(match, "The stream has ended").rows.names
}

/// A system without volumes and without changes in its folders, unless the test says so.
func testServices(
    _ files: any FileSystem, home: VFSPath = .root,
    watch: @escaping @Sendable (VFSPath) async throws -> FolderWatch = { _ in
        FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged }
    },
    volumes: @escaping @Sendable () -> AsyncStream<[VFSPath: MountedVolume]> = { AsyncStream { $0.finish() } },
    library: @escaping @Sendable ([FavouriteFolder]) throws -> ConnectionLibrary = { _ in
        throw VFSError.unsupported(operation: "library")
    },
    eject: @escaping @Sendable (VFSPath) async throws -> Void = { _ in }
) -> FolderServices {
    FolderServices(
        fileSystem: { $0 == files.id ? files : nil },
        watch: watch,
        volumes: volumes, isPrivacyDenial: { _ in false }, homeFolder: home, library: library, eject: eject)
}

/// The volumes of the Mac, which the test changes. Each reader hears the list now and after each change.
final class VolumeFeed: Sendable {
    private struct State {
        var volumes: [VFSPath: MountedVolume] = [:]
        var readers: [UUID: AsyncStream<[VFSPath: MountedVolume]>.Continuation] = [:]
    }

    private let state = Mutex(State())

    var stream: @Sendable () -> AsyncStream<[VFSPath: MountedVolume]> {
        { [self] in
            let (stream, continuation) = AsyncStream.makeStream(of: [VFSPath: MountedVolume].self)
            let id = UUID()
            let now = state.withLock { state in
                state.readers[id] = continuation
                return state.volumes
            }
            continuation.yield(now)
            continuation.onTermination = { [self] _ in _ = state.withLock { $0.readers.removeValue(forKey: id) } }
            return stream
        }
    }

    func set(_ volumes: [VFSPath: MountedVolume]) {
        let readers = state.withLock { state in
            state.volumes = volumes
            return Array(state.readers.values)
        }
        for reader in readers { reader.yield(volumes) }
    }
}

/// Lets everything run that waits for the main actor now.
@MainActor func mainActorTurns() async {
    for _ in 0..<20 { await Task {}.value }
}
