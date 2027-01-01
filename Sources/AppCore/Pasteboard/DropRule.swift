import VFS

/// What a drop or a paste does with the items.
package enum FileOperation: Hashable, Sendable { case move, copy, link }

/// What the modifier keys ask for (ui.md section 4.4).
package enum OperationChoice: Hashable, Sendable {
    case automatic, move, copy, link

    package init(option: Bool, command: Bool, control: Bool) {
        self =
            switch (option, command, control) {
            case (true, _, true): .link
            case (true, _, false): .copy
            case (false, true, _): .move
            case (false, false, _): .automatic
            }
    }
}

package enum DropRefusal: Error, Hashable, Sendable {
    case readOnly, notConnected, alreadyThere, intoItself, notAllowedBySource, notAvailable

    /// A folder that refuses the items can lead to one that takes them. But a drag begins over its own item, which must
    /// not open.
    var allowsSpringLoading: Bool { self != .intoItself && self != .notAvailable }
}

/// What a drop that hovers would do.
package struct DropOffer: Hashable, Sendable {
    package let operation: FileOperation
    /// A forced move between two volumes, as far as the mount points tell. The drop is taken all the same, because only it
    /// knows for certain, and then refused with the reason.
    package let isRefusedAtDrop: Bool
}

extension Result where Success == DropOffer, Failure == DropRefusal {
    package var allowsSpringLoading: Bool {
        if case .failure(let refusal) = self { refusal.allowsSpringLoading } else { true }
    }
}

/// What is known of the items whatever folder they go into. There can be 100,000 of them, and a drag asks about one folder
/// after another, so a folder only looks things up here.
struct DropItems {
    fileprivate let locations: Set<Location>
    /// The folders that they are in.
    fileprivate let parents: Set<Location>
    /// Empty without items.
    fileprivate let fileSystems: Set<FileSystemID>

    /// `hasUnresolved`: there are also local items of which only the numbers are known.
    init(_ items: [Location], hasUnresolved: Bool = false) {
        locations = Set(items)
        parents = Set(items.lazy.compactMap(\.parent))
        fileSystems = Set(items.lazy.map(\.fileSystem)).union(hasUnresolved ? [.local] : [])
    }
}

/// Where the dropped items are, seen from the folder that they go into.
struct DropPlacement {
    let isEmpty: Bool
    /// One of them is in the folder already.
    let isAlreadyThere: Bool
    /// The folder is one of them, or is in one.
    let isIntoItself: Bool
    let isOneFileSystem: Bool

    init(_ items: DropItems, in folder: Location) {
        isEmpty = items.fileSystems.isEmpty
        isAlreadyThere = items.parents.contains(folder)
        isIntoItself = folder.enclosing.contains(where: items.locations.contains)
        isOneFileSystem = items.fileSystems == [folder.fileSystem]
    }
}

extension Location {
    /// nil for the root.
    fileprivate var parent: Location? { path.parent.map { Location(fileSystem: fileSystem, path: $0) } }

    func isDirectly(in folder: Location) -> Bool { parent == folder }
}

/// What is known of a drop, for its badge or when it is accepted.
struct DropFacts {
    let placement: DropPlacement
    /// Or of one server.
    let isOneVolume: Bool
    /// Of the folder. nil when nobody knows them yet, which refuses nothing.
    let capabilities: Capabilities?
    /// Of the folder.
    let isConnected: Bool

    /// The only decision about a drop or a paste (ui.md section 4.4). The answer to a forced move is `move` also between
    /// two volumes: whoever carries it out refuses it there and says why. `besideItself` allows items that are in the
    /// folder already.
    func operation(
        allowed: Set<FileOperation>, choice: OperationChoice, besideItself: Bool = false
    ) -> Result<FileOperation, DropRefusal> {
        // What is wrong with the items comes first: whether the folder springs open depends on it.
        if placement.isEmpty { return .failure(.notAvailable) }
        if placement.isIntoItself { return .failure(.intoItself) }
        guard isConnected else { return .failure(.notConnected) }
        if capabilities?.readOnly == true { return .failure(.readOnly) }
        if placement.isAlreadyThere && !besideItself { return .failure(.alreadyThere) }
        let forced: FileOperation? =
            switch choice {
            case .move: .move
            case .copy: .copy
            case .link: placement.isOneFileSystem && capabilities?.symlinks == true ? .link : nil
            case .automatic: nil
            }
        if let forced { return allowed.contains(forced) ? .success(forced) : .failure(.notAllowedBySource) }
        if isOneVolume && allowed.contains(.move) { return .success(.move) }
        return allowed.contains(.copy) ? .success(.copy) : .failure(.notAllowedBySource)
    }
}
