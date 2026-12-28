import Foundation
import LocalFS
import VFS

/// What a pane needs from the system. Tests replace it.
public struct FolderServices: Sendable {
    /// nil for a file system that is not known.
    package var fileSystem: @Sendable (FileSystemID) -> (any FileSystem)?
    /// Asked for local folders only.
    package var watch: @Sendable (VFSPath) async throws -> FolderWatch
    /// The volumes by mount point, now and after each change.
    package var volumes: @Sendable () -> AsyncStream<[VFSPath: MountedVolume]>
    package var isPrivacyDenial: @Sendable (VFSPath) async -> Bool
    package var homeFolder: VFSPath

    package init(
        fileSystem: @escaping @Sendable (FileSystemID) -> (any FileSystem)?,
        watch: @escaping @Sendable (VFSPath) async throws -> FolderWatch,
        volumes: @escaping @Sendable () -> AsyncStream<[VFSPath: MountedVolume]>,
        isPrivacyDenial: @escaping @Sendable (VFSPath) async -> Bool,
        homeFolder: VFSPath
    ) {
        self.fileSystem = fileSystem
        self.watch = watch
        self.volumes = volumes
        self.isPrivacyDenial = isPrivacyDenial
        self.homeFolder = homeFolder
    }

    public static let system: FolderServices = {
        let local = LocalFS()
        return FolderServices(
            fileSystem: { $0 == .local ? local : nil },
            watch: { try await FolderWatch(system: $0) },
            volumes: mountedVolumes,
            isPrivacyDenial: { await local.isPrivacyDenial(at: $0) },
            homeFolder: LocalFS.homeFolder)
    }()

    @Sendable private static func mountedVolumes() -> AsyncStream<[VFSPath: MountedVolume]> {
        let (mounted, continuation) = AsyncStream.makeStream(
            of: [VFSPath: MountedVolume].self, bufferingPolicy: .bufferingNewest(1))
        let reading = Task {
            for await volumes in VolumeList().updates() {
                let pairs = volumes.map { ($0.path, MountedVolume(name: $0.name, uuid: $0.uuid)) }
                continuation.yield(Dictionary(pairs) { first, _ in first })
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in reading.cancel() }
        return mounted
    }
}

/// What a pane has to know of a volume.
package struct MountedVolume: Equatable, Sendable {
    package let name: String
    /// nil when the system has none, as for some network volumes.
    package let uuid: UUID?

    package init(name: String, uuid: UUID? = nil) {
        self.name = name
        self.uuid = uuid
    }
}

/// A local folder that is watched for as long as somebody reads `changes`.
package struct FolderWatch: Sendable {
    package let changes: AsyncStream<DirectoryChange>
    /// As `DirectoryWatcher.polls`.
    package let polls: Bool
    /// Where the folder is now. `.unchanged` when no bookmark could be made.
    package let locate: @Sendable () async -> FolderBookmark.Whereabouts

    package init(
        changes: AsyncStream<DirectoryChange>, polls: Bool,
        locate: @escaping @Sendable () async -> FolderBookmark.Whereabouts
    ) {
        self.changes = changes
        self.polls = polls
        self.locate = locate
    }

    /// Returns as soon as the events run. The bookmark is made beside that, because it can take longer.
    fileprivate init(system folder: VFSPath) async throws {
        let watcher = try await DirectoryWatcher(folder)
        let bookmark = Task { try? await FolderBookmark(folder) }
        self.init(changes: watcher.changes, polls: watcher.polls) {
            await bookmark.value?.locate() ?? .unchanged
        }
    }
}
