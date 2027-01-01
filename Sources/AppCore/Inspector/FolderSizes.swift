import EngineProtocol
import Observation
import VFS

/// The sizes of folders, measured on request and kept for the session, for all windows (ui.md section 2.4).
@MainActor @Observable
final class FolderSizes {
    /// At a time for each connection (ui.md section 17, decision 12), and for the files of this Mac.
    private static let walksPerConnection = 2

    private(set) var sizes: [Location: FolderSize] = [:]
    /// The folders that somebody still waits for.
    private var wanted: [ObjectIdentifier: Set<Location>] = [:]

    private struct Walks {
        /// The next one is the last.
        var waiting: [Location] = []
        var running: [Location: Task<Void, Never>] = [:]
        /// Those of `running` in whose folder something has changed since.
        var overtaken: Set<Location> = []
    }
    /// Where the folders are that were opened through a symlink.
    @ObservationIgnored private var realPlaces: [Location: Location] = [:]
    @ObservationIgnored private var walks: [ConnectionID?: Walks] = [:]
    @ObservationIgnored private let measureTree: @MainActor (Location) -> AsyncThrowingStream<TreeSize, any Error>

    init(measureTree: @escaping @MainActor (Location) -> AsyncThrowingStream<TreeSize, any Error>) {
        self.measureTree = measureTree
    }

    isolated deinit {
        for task in walks.values.flatMap(\.running.values) { task.cancel() }
    }

    func isCalculating(for owner: ObjectIdentifier) -> Bool { wanted[owner] != nil }

    /// Measures those whose sizes are not known. All are on one connection.
    func calculate(_ folders: [Location], for owner: ObjectIdentifier) {
        guard let connection = folders.first.map(\.fileSystem.connectionID) else { return }
        // In a copy, so that many folders are one change.
        var sizes = sizes
        var new: [Location] = []
        var wanted = wanted[owner] ?? []
        for folder in folders {
            switch sizes[folder] {
            case .known: continue
            case .measuring: break
            case .outdated, .failed, nil:
                sizes[folder] = .measuring(nil)
                new.append(folder)
            }
            wanted.insert(folder)
        }
        guard !wanted.isEmpty else { return }
        self.sizes = sizes
        self.wanted[owner] = wanted
        walks[connection, default: Walks()].waiting.insert(contentsOf: new.reversed(), at: 0)
        walkOn(connection)
    }

    /// Stops the walks that nobody else waits for. The sizes that are known stay.
    func cancel(for owner: ObjectIdentifier) {
        guard var folders = wanted.removeValue(forKey: owner) else { return }
        for others in wanted.values { folders.subtract(others) }
        var sizes = sizes
        for folder in folders { sizes[folder] = nil }
        self.sizes = sizes
        for connection in Set(folders.map(\.fileSystem.connectionID)) {
            walks[connection]?.waiting.removeAll(where: folders.contains)
            for folder in folders { walks[connection]?.running.removeValue(forKey: folder)?.cancel() }
            walks[connection]?.overtaken.subtract(folders)
            walkOn(connection)
        }
    }

    /// Sizes are kept under the real place of a folder. Its tab, the watcher and the jobs know it by the other one.
    func add(_ folder: Location, at realPlace: Location) { realPlaces[folder] = realPlace }

    /// Something in this folder has changed: drops the sizes of everything in it and of the folders that it is in. A walk
    /// that is under way goes on.
    func drop(around folder: Location) {
        for folder in [folder, realPlaces[folder]].compactMap(\.self) {
            for (location, size) in sizes where location.isWithin(folder) || folder.isWithin(location) {
                if case .measuring = size {
                    let connection = location.fileSystem.connectionID
                    if walks[connection]?.running[location] != nil { walks[connection]?.overtaken.insert(location) }
                } else {
                    sizes[location] = nil
                }
            }
        }
    }

    private func walkOn(_ connection: ConnectionID?) {
        while let walks = walks[connection], walks.running.count < Self.walksPerConnection,
            let folder = self.walks[connection]?.waiting.popLast()
        {
            self.walks[connection]?.running[folder] = Task { [weak self, measureTree] in
                var last: TreeSize?
                var end: FolderSize?
                do {
                    for try await size in measureTree(folder) {
                        guard !Task.isCancelled else { return }
                        last = size
                        self?.sizes[folder] = .measuring(size)
                    }
                    let isOvertaken = self?.walks[connection]?.overtaken.contains(folder) == true
                    end = last.map(isOvertaken ? FolderSize.outdated : FolderSize.known)
                } catch {
                    end = .failed(TransferQueueModel.vfsError(error))
                }
                guard !Task.isCancelled, let self else { return }
                ended(folder, end, on: connection)
            }
        }
    }

    private func ended(_ folder: Location, _ size: FolderSize?, on connection: ConnectionID?) {
        sizes[folder] = size
        for owner in Array(wanted.keys) {
            wanted[owner]?.remove(folder)
            if wanted[owner]?.isEmpty == true { wanted[owner] = nil }
        }
        walks[connection]?.running[folder] = nil
        walks[connection]?.overtaken.remove(folder)
        walkOn(connection)
    }
}
