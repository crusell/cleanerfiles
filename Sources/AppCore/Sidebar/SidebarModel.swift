import ConnectionStore
import Diagnostics
import Foundation
import Observation
import VFS

/// One row of the sidebar.
public struct SidebarItem: Identifiable, Equatable, Sendable {
    public enum ID: Hashable, Sendable {
        case favourite(UUID)
        case volume(VFSPath)
        case tag(Int)
        case server(ConnectionID)
    }

    public let id: ID
    public let name: String
    /// nil for a tag and a server.
    public var location: Location?
    /// The folder of a favourite was not found when it was last opened.
    public var isMissing = false
    public var canEject = false
}

public struct SidebarSection: Equatable, Sendable {
    public enum Kind: Sendable { case favourites, locations, servers, tags }

    public let kind: Kind
    public let items: [SidebarItem]
}

/// What the sidebars of all windows list (design-spec.md section 2.2).
@MainActor @Observable
public final class SidebarModel {
    private var favourites: [FavouriteFolder] = []
    private var missing: Set<UUID> = []
    /// The favourite ones.
    private(set) var servers: [ConnectionSpec] = []
    /// False until the stored favourites have been read, and when they cannot be.
    private var canStore = false
    private var volumes: [VFSPath: MountedVolume] = [:]
    private let tags: [String]
    @ObservationIgnored private let services: FolderServices
    @ObservationIgnored private let log = Log(.appCore)
    /// nil when the stored favourites cannot be read. They are then left as they are.
    @ObservationIgnored let library: Task<ConnectionLibrary?, Never>
    @ObservationIgnored private var following: [Task<Void, Never>] = []

    /// `tags`: the names of the system's labels, in their order.
    init(services: FolderServices, tags: [String] = []) {
        self.services = services
        self.tags = tags
        library = Task.detached { [log] in
            do {
                return try services.library(services.defaultFavourites)
            } catch {
                log.error("Cannot read the favourites: \(.public(String(reflecting: type(of: error))))")
                return nil
            }
        }
        following = [
            Task { [weak self, library] in
                guard let changes = await library.value?.changes() else { return }
                for await contents in changes {
                    self?.favourites = contents.sortedFavourites
                    self?.servers = Self.favouriteServers(in: contents)
                    self?.canStore = true
                }
            },
            Task { [weak self, volumes = services.volumes()] in
                for await mounted in volumes { self?.volumes = mounted }
            },
        ]
    }

    deinit {
        for task in following { task.cancel() }
    }

    public var sections: [SidebarSection] {
        [
            SidebarSection(
                kind: .favourites,
                items: favourites.map {
                    SidebarItem(
                        id: .favourite($0.id), name: $0.name, location: $0.location, isMissing: missing.contains($0.id))
                }),
            SidebarSection(kind: .locations, items: volumeItems),
            SidebarSection(kind: .servers, items: serverItems),
            SidebarSection(
                kind: .tags, items: tags.enumerated().map { SidebarItem(id: .tag($0.offset), name: $0.element) }),
        ]
    }

    /// The startup volume first, the others by name.
    private var volumeItems: [SidebarItem] {
        volumes.sorted { one, other in
            if one.key == .root || other.key == .root { return other.key != .root }
            let order = one.value.name.localizedStandardCompare(other.value.name)
            return order == .orderedSame ? one.key.typed < other.key.typed : order == .orderedAscending
        }
        .map { path, volume in
            SidebarItem(
                id: .volume(path), name: volume.name, location: Location(fileSystem: .local, path: path),
                canEject: volume.canEject)
        }
    }

    /// The first item that stands for this folder, else the server that it is on.
    public func item(at location: Location) -> SidebarItem.ID? {
        sections.lazy.flatMap(\.items).first { $0.location == location }?.id ?? serverItem(for: location.fileSystem)
    }

    /// The name of the system's label at this place among the tags.
    package func tag(_ index: Int) -> String? {
        tags.indices.contains(index) ? tags[index] : nil
    }

    /// For the highlight while the items with a tag show.
    public func item(taggedWith tag: String) -> SidebarItem.ID? {
        tags.firstIndex(of: tag).map(SidebarItem.ID.tag)
    }

    // MARK: - Favourites

    public func canAddFavourite(_ location: Location) -> Bool {
        canStore && location.fileSystem == .local && !favourites.contains { $0.location == location }
    }

    /// Adds a local folder as the last favourite.
    public func addFavourite(_ location: Location) async {
        guard location.fileSystem == .local, let found = await FoundFolder.find(location.path, bookmark: nil) else {
            return
        }
        // The root has no name of its own.
        let name = volumes[location.path]?.name ?? location.path.name
        await change { library in
            guard await !library.contents.favourites.contains(where: { $0.location == location }) else { return }
            try await library.save(
                FavouriteFolder(name: name, location: location, bookmark: found.bookmark))
        }
    }

    public func removeFavourite(_ id: UUID) async {
        await change { try await $0.deleteFavourite(id) }
    }

    /// `index`: the place in the list without this favourite.
    public func moveFavourite(_ id: UUID, to index: Int) async {
        // At once, or the row would first jump back to where it was dragged from.
        if let position = favourites.firstIndex(where: { $0.id == id }) {
            let favourite = favourites.remove(at: position)
            favourites.insert(favourite, at: min(max(index, 0), favourites.count))
        }
        await change { try await $0.moveFavourite(id, to: index) }
    }

    private func change(_ body: @Sendable (ConnectionLibrary) async throws -> Void) async {
        guard let library = await library.value else { return }
        do {
            try await body(library)
        } catch {
            log.error("Cannot store the favourites: \(.public(String(reflecting: type(of: error))))")
            favourites = await library.contents.sortedFavourites
        }
    }

    // MARK: - Connections

    /// Throws when the library could not be read.
    func savedConnections() async throws -> Set<ConnectionID> {
        Set(try await openLibrary().contents.connections.map(\.id))
    }

    private func openLibrary() async throws -> ConnectionLibrary {
        guard let library = await library.value else { throw CocoaError(.fileReadUnknown) }
        return library
    }

    // MARK: - Opening

    /// Where the item leads now. Stores the new place of a favourite that was renamed or moved. nil when there is no such
    /// folder, and the item then says so.
    func locate(_ id: SidebarItem.ID) async -> Location? {
        switch id {
        case .tag, .server: return nil
        case .volume(let path): return Location(fileSystem: .local, path: path)
        case .favourite(let id):
            guard let favourite = favourites.first(where: { $0.id == id }) else { return nil }
            guard favourite.location.fileSystem == .local else { return favourite.location }
            guard let found = await FoundFolder.find(favourite.location.path, bookmark: favourite.bookmark) else {
                missing.insert(id)
                return nil
            }
            missing.remove(id)
            let location = Location(fileSystem: .local, path: found.path)
            if location != favourite.location || found.bookmark != favourite.bookmark {
                await change { library in
                    // It may have been removed in the meantime.
                    guard var stored = await library.contents.favourites.first(where: { $0.id == id }) else { return }
                    if location != stored.location { stored.name = location.path.name }
                    stored.location = location
                    stored.bookmark = found.bookmark
                    try await library.save(stored)
                }
            }
            return location
        }
    }

}

/// The pins are in the one library that the app has open. Each call waits until that has been read.
extension SidebarModel: CertificatePinStore {
    public func storeCertificatePin(_ sha256: Data, acceptedFor spec: ConnectionSpec) async throws {
        try await openLibrary().storeCertificatePin(sha256, acceptedFor: spec)
    }

    public func deleteCertificatePin(_ sha256: Data, for id: ConnectionID) async throws {
        try await openLibrary().deleteCertificatePin(sha256, for: id)
    }

    public func certificatePin(for id: ConnectionID) async -> Data? {
        await library.value?.certificatePin(for: id)
    }
}

/// As for the pins.
extension SidebarModel: UnencryptedAcknowledgementStore {
    public func hasAcknowledgedUnencrypted(_ spec: ConnectionSpec) async -> Bool {
        await library.value?.hasAcknowledgedUnencrypted(spec) ?? false
    }

    public func acknowledgeUnencrypted(acceptedFor spec: ConnectionSpec) async throws {
        try await openLibrary().acknowledgeUnencrypted(acceptedFor: spec)
    }
}

extension FolderServices {
    /// They get no bookmark: making one reads folders that macOS protects, before the user has asked for them.
    fileprivate var defaultFavourites: [FavouriteFolder] {
        let folders = [homeFolder] + ["Desktop", "Documents", "Downloads"].compactMap { try? homeFolder.appending($0) }
        return folders.map { FavouriteFolder(name: $0.name, location: Location(fileSystem: .local, path: $0)) }
    }
}
