import ConnectionStore
import Foundation
import LocalFS
import VFS

/// What the panes and the sidebar need from the system. Tests replace it.
public struct FolderServices: Sendable {
    /// nil for a file system that is not known.
    package var fileSystem: @Sendable (FileSystemID) -> (any FileSystem)?
    /// Asked for local folders only.
    package var watch: @Sendable (VFSPath) async throws -> FolderWatch
    /// The volumes by mount point, now and after each change.
    package var volumes: @Sendable () -> AsyncStream<[VFSPath: MountedVolume]>
    package var isPrivacyDenial: @Sendable (VFSPath) async -> Bool
    package var homeFolder: VFSPath
    /// The local folder at a path or, when there is none, where its bookmark leads. nil when it is gone.
    package var findFolder: @Sendable (VFSPath, Data?) async -> FoundFolder?
    /// Opens the stored connections and favourites, with these favourites when none were ever stored. For one caller:
    /// two libraries on the same files would overwrite each other's changes.
    package var library: @Sendable ([FavouriteFolder]) throws -> ConnectionLibrary
    /// The file of the prepared transfers, for one caller. nil when they are not kept.
    package var transferLists: @Sendable () -> TransferListStore?
    /// Unmounts the volume with this mount point.
    package var eject: @Sendable (VFSPath) async throws -> Void
    /// Searches the local volumes until the reader of the stream is cancelled.
    package var search: @Sendable (SearchRequest) -> AsyncStream<SearchEvent>
    /// Asked for local items only.
    package var tags: @Sendable (VFSPath) async throws -> [String]
    /// Where a local folder that was opened through symlinks really is.
    package var realPath: @Sendable (VFSPath) async -> VFSPath
    /// Mounts SMB shares and finds them mounted. nil where nothing mounts.
    package var shares: (any ShareMounter)?

    package init(
        fileSystem: @escaping @Sendable (FileSystemID) -> (any FileSystem)?,
        watch: @escaping @Sendable (VFSPath) async throws -> FolderWatch,
        volumes: @escaping @Sendable () -> AsyncStream<[VFSPath: MountedVolume]>,
        isPrivacyDenial: @escaping @Sendable (VFSPath) async -> Bool,
        homeFolder: VFSPath,
        findFolder: @escaping @Sendable (VFSPath, Data?) async -> FoundFolder? = { _, _ in nil },
        library: @escaping @Sendable ([FavouriteFolder]) throws -> ConnectionLibrary = { _ in
            throw VFSError.unsupported(operation: "library")
        },
        transferLists: @escaping @Sendable () -> TransferListStore? = { nil },
        eject: @escaping @Sendable (VFSPath) async throws -> Void = { _ in
            throw VFSError.unsupported(operation: "eject")
        },
        search: @escaping @Sendable (SearchRequest) -> AsyncStream<SearchEvent> = { _ in AsyncStream { $0.finish() } },
        tags: @escaping @Sendable (VFSPath) async throws -> [String] = { _ in
            throw VFSError.unsupported(operation: "tags")
        },
        realPath: @escaping @Sendable (VFSPath) async -> VFSPath = { $0 },
        shares: (any ShareMounter)? = nil
    ) {
        self.fileSystem = fileSystem
        self.watch = watch
        self.volumes = volumes
        self.isPrivacyDenial = isPrivacyDenial
        self.homeFolder = homeFolder
        self.findFolder = findFolder
        self.library = library
        self.transferLists = transferLists
        self.eject = eject
        self.search = search
        self.tags = tags
        self.realPath = realPath
        self.shares = shares
    }

    /// The same services, which also reach the folders of a connection.
    package func reaching(
        _ connections: @escaping @Sendable (ConnectionID) -> any FileSystem
    ) -> FolderServices {
        var copy = self
        copy.fileSystem = { [fileSystem] id in
            if case .connection(let connection) = id { connections(connection) } else { fileSystem(id) }
        }
        return copy
    }

    public static let system: FolderServices = {
        let local = LocalFS()
        return FolderServices(
            fileSystem: { $0 == .local ? local : nil },
            watch: { try await FolderWatch(system: $0) },
            volumes: mountedVolumes,
            isPrivacyDenial: { await local.isPrivacyDenial(at: $0) },
            homeFolder: LocalFS.homeFolder,
            findFolder: { await FoundFolder.find($0, bookmark: $1) },
            library: { favourites in
                try ConnectionLibrary(
                    directory: ConnectionLibrary.defaultDirectory, defaultFavourites: favourites)
            },
            transferLists: { TransferListStore(directory: ConnectionLibrary.defaultDirectory) },
            eject: { path in
                let list = VolumeList()
                guard let volume = await list.volumes().first(where: { $0.path == path }) else {
                    throw VFSError.notFound(path)
                }
                try await list.eject(volume)
            },
            search: { LocalSearch(fileSystem: local).events(for: $0) },
            tags: { try await local.lazyAttributes(of: $0).tags },
            realPath: { resolved($0) },
            shares: NetworkShareMounter())
    }()

    @Sendable private static func mountedVolumes() -> AsyncStream<[VFSPath: MountedVolume]> {
        let (mounted, continuation) = AsyncStream.makeStream(
            of: [VFSPath: MountedVolume].self, bufferingPolicy: .bufferingNewest(1))
        let reading = Task {
            for await volumes in VolumeList().updates() {
                let pairs = volumes.map { ($0.path, MountedVolume($0)) }
                continuation.yield(Dictionary(pairs) { first, _ in first })
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in reading.cancel() }
        return mounted
    }
}

/// What a pane and the sidebar have to know of a volume.
package struct MountedVolume: Equatable, Sendable {
    package let name: String
    /// nil when the system has none, as for some network volumes.
    package let uuid: UUID?
    package let canEject: Bool

    package init(name: String, uuid: UUID? = nil, canEject: Bool = false) {
        self.name = name
        self.uuid = uuid
        self.canEject = canEject
    }

    fileprivate init(_ volume: Volume) {
        self.init(name: volume.name, uuid: volume.uuid, canEject: volume.isEjectable || !volume.isLocal)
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
