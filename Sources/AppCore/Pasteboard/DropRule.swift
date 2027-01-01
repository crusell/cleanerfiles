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
}

/// Where the dropped items are, seen from the folder that they go into.
struct DropPlacement {
    let isEmpty: Bool
    /// One of them is in the folder already.
    let isAlreadyThere: Bool
    /// The folder is one of them, or is in one.
    let isIntoItself: Bool
    let isOneFileSystem: Bool

    /// `hasUnresolved`: there are also local items of which only the numbers are known.
    init(_ items: [Location], hasUnresolved: Bool = false, in folder: Location) {
        isEmpty = items.isEmpty && !hasUnresolved
        isAlreadyThere = items.contains { $0.isDirectly(in: folder) }
        isIntoItself = items.contains {
            $0.fileSystem == folder.fileSystem && folder.path.components.starts(with: $0.path.components)
        }
        isOneFileSystem =
            !isEmpty && items.allSatisfy { $0.fileSystem == folder.fileSystem }
            && (!hasUnresolved || folder.fileSystem == .local)
    }
}

extension Location {
    func isDirectly(in folder: Location) -> Bool {
        fileSystem == folder.fileSystem && path.components.count == folder.path.components.count + 1
            && path.components.starts(with: folder.path.components)
    }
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
        guard isConnected else { return .failure(.notConnected) }
        if capabilities?.readOnly == true { return .failure(.readOnly) }
        if placement.isEmpty { return .failure(.notAvailable) }
        if placement.isIntoItself { return .failure(.intoItself) }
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
